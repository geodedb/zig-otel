// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// ENG-8138: forceFlush and shutdown have one limit for all they export, and
// do not wait again and again for a collector that does not answer.

const std = @import("std");
const builtin = @import("builtin");
const otel = @import("otel");
const build_options = @import("build_options");

const allocator = std.testing.allocator;
const exp = otel.sdk.exporter;
const time_limit = otel.internal.time_limit;
const TracerProvider = otel.sdk.trace.TracerProvider;
const Context = otel.api.context.Context;

/// Behaves like an OTLP exporter whose collector never answers.
const StuckExporter = struct {
    calls: std.atomic.Value(u32) = .init(0),
    /// Wait for the caller's limit, as with a long timeout of its own.
    waits: bool = false,
    limited: std.atomic.Value(bool) = .init(false),

    fn spans(self: *StuckExporter) exp.SpanExporter {
        return .{ .ctx = self, .exportFn = exportSpans, .shutdownFn = shutdown, .forceFlushFn = flush };
    }

    fn exportSpans(ctx: ?*anyopaque, _: []const exp.SpanData) anyerror!exp.SpanExportResult {
        const self: *StuckExporter = @ptrCast(@alignCast(ctx.?));
        _ = self.calls.fetchAdd(1, .acq_rel);
        const limit = time_limit.current();
        if (limit != .none) self.limited.store(true, .release);
        if (self.waits and limit != .none) {
            var never: std.Io.Event = .unset;
            _ = time_limit.waitUntil(&never, limit);
        }
        return error.Timeout;
    }

    fn shutdown(_: ?*anyopaque) void {}
    fn flush(_: ?*anyopaque, _: u64) anyerror!void {}
};

fn endSpans(tp: *TracerProvider, count: usize) !void {
    const tracer = tp.tracer(.{ .name = "eng-8138" });
    for (0..count) |_| {
        const span = try tracer.startSpan(Context.empty(), "work", .{});
        span.end(null);
    }
}

/// A provider with three batches of one span in its queue.
fn threeBatches(exporter: *StuckExporter, workers: u32) !TracerProvider {
    var tp = try TracerProvider.init(allocator, .{
        .default_exporter = exporter.spans(),
        .bsp_options = .{ .max_export_batch_size = 100, .schedule_delay_ms = 0, .async_workers = workers },
    });
    errdefer tp.deinit();
    try endSpans(&tp, 3);
    tp.default_processor.batch.options.max_export_batch_size = 1;
    return tp;
}

test "forceFlush passes its limit on and keeps the spans it did not reach" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    var exporter: StuckExporter = .{ .waits = true };
    var tp = try threeBatches(&exporter, 0);
    defer tp.deinit();
    try std.testing.expectError(error.ExportTimeout, tp.forceFlush(50));
    try std.testing.expect(exporter.limited.load(.acquire));
    try std.testing.expectEqual(1, exporter.calls.load(.acquire));
    try std.testing.expectEqual(2, tp.default_processor.batch.queue.items.len);
    exporter.waits = false;
}

test "shutdown waits only once for a collector that does not answer" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    for ([_]u32{ 0, 1 }) |workers| {
        var exporter: StuckExporter = .{};
        {
            var tp = try threeBatches(&exporter, workers);
            defer tp.deinit();
        }
        try std.testing.expectEqual(1, exporter.calls.load(.acquire));
        try std.testing.expect(exporter.limited.load(.acquire));
    }
}

test "forceFlush is shorter than the timeout of a silent collector" {
    if (build_options.otel_disabled or !build_options.use_devnw_tls or builtin.single_threaded) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var buf: [64]u8 = undefined;
    // Longer than the test may take.
    var exporter = try otel.exporters.otlp_http.OtlpHttpExporter.init(allocator, .{
        .endpoint = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()}),
        .allow_loopback = true,
        .timeout_ms = std.time.ms_per_hour,
    });
    defer exporter.deinit();
    exporter.io = io;
    var tp = try TracerProvider.init(allocator, .{ .default_exporter = exporter.spanExporter() });
    defer tp.deinit();
    try endSpans(&tp, 1);
    try std.testing.expectError(error.ExportTimeout, tp.forceFlush(100));
}
