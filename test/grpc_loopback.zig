// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// OTLP/gRPC exports to a grpc-zig server in the same process, with
// `-Dotel_use_devnw_grpc=true`; other builds skip them.

const std = @import("std");
const otel = @import("otel");
const helpers = @import("grpc_test_helpers.zig");

const allocator = std.testing.allocator;
const AttributeSet = otel.internal.attributes.AttributeSet;

const Loopback = struct {
    server: *helpers.Server,
    exporter: otel.exporters.otlp_grpc.OtlpGrpcExporter,
    endpoint_buf: [64]u8,
    resource: otel.sdk.resource.Resource,

    fn init(self: *Loopback) !void {
        self.server = try helpers.startLoopbackGrpc(allocator);
        errdefer self.server.shutdown();
        self.exporter = try .init(allocator, .{
            .endpoint = try self.server.endpoint(&self.endpoint_buf),
            .protocol = .grpc,
            .allow_loopback = true,
            .timeout_ms = 20_000,
        });
        self.exporter.io = std.testing.io;
        self.resource = .init(allocator);
    }

    fn deinit(self: *Loopback) void {
        self.resource.deinit();
        self.exporter.deinit();
        self.server.shutdown();
    }

    fn expectRequest(self: *Loopback, count: usize, expected: []const u8) !void {
        try std.testing.expectEqual(count, self.server.requestCount());
        const received = try self.server.lastRequest(allocator);
        defer allocator.free(received);
        try std.testing.expectEqualSlices(u8, expected, received);
    }
};

test "spans and log records reach a gRPC server" {
    var loopback: Loopback = undefined;
    try loopback.init();
    defer loopback.deinit();
    var attributes: AttributeSet = .init(allocator);
    defer attributes.deinit();
    try attributes.putString("k", "v");

    const spans = [_]otel.sdk.exporter.SpanData{.{
        .name = "x",
        .span_context = .{
            .trace_id = .{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 } },
            .span_id = .{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8 } },
        },
        .start_unix_nano = 1,
        .end_unix_nano = 2,
        .attributes = &attributes,
        .events = &.{},
        .links = &.{},
        .instrumentation_scope = .{ .name = "t" },
        .resource = &loopback.resource,
    }};
    const span_body = try otel.exporters.otlp_http.encodeSpansProto(allocator, &spans);
    defer allocator.free(span_body);
    for (1..4) |count| {
        try std.testing.expectEqual(.success, try loopback.exporter.spanExporter().exportSpans(&spans));
        try loopback.expectRequest(count, span_body);
    }

    const logs = [_]otel.sdk.exporter.LogData{.{
        .record = .{ .body = .{ .string = "hello" } },
        .instrumentation_scope = .{ .name = "t" },
        .resource = &loopback.resource,
    }};
    const log_body = try otel.exporters.otlp_http.encodeLogsProto(allocator, &logs);
    defer allocator.free(log_body);
    try std.testing.expectEqual(.success, try loopback.exporter.logExporter().exportLogs(&logs));
    try loopback.expectRequest(4, log_body);
}

test "the loopback gRPC server stops without a client" {
    for (0..20) |_| {
        const server = try helpers.startLoopbackGrpc(allocator);
        server.shutdown();
    }
}
