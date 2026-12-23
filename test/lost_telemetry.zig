// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// ENG-8138: telemetry that could not be exported is reported by forceFlush,
// counted, and named in one warning at shutdown.

const std = @import("std");
const builtin = @import("builtin");
const otel = @import("otel");
const build_options = @import("build_options");

const allocator = std.testing.allocator;
const exp = otel.sdk.exporter;
const linux = std.os.linux;

/// Rejects everything.
const Rejecting = struct {
    calls: u32 = 0,

    fn spans(self: *Rejecting) exp.SpanExporter {
        return .{ .ctx = self, .exportFn = exportSpans, .shutdownFn = shutdown, .forceFlushFn = flush };
    }

    fn logs(self: *Rejecting) exp.LogExporter {
        return .{ .ctx = self, .exportFn = exportLogs, .shutdownFn = shutdown, .forceFlushFn = flush };
    }

    fn exportSpans(ctx: ?*anyopaque, _: []const exp.SpanData) anyerror!exp.SpanExportResult {
        const self: *Rejecting = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        return error.Rejected;
    }

    /// Like an exporter that has no error to name.
    fn exportLogs(ctx: ?*anyopaque, _: []const exp.LogData) anyerror!exp.SpanExportResult {
        const self: *Rejecting = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        return if (self.calls == 1) error.Rejected else .failure;
    }

    fn shutdown(_: ?*anyopaque) void {}
    fn flush(_: ?*anyopaque, _: u64) anyerror!void {}
};

/// Collects what is written to stderr, where `std.log` writes to.
const Stderr = struct {
    original: i32,
    file: i32,
    buf: [4096]u8 = undefined,

    fn capture() !Stderr {
        const original = try descriptor(linux.dup(2));
        const file = try descriptor(linux.memfd_create("stderr", 0));
        _ = try descriptor(linux.dup2(file, 2));
        return .{ .original = original, .file = file };
    }

    fn end(self: *Stderr) ![]const u8 {
        _ = try descriptor(linux.dup2(self.original, 2));
        _ = linux.close(self.original);
        defer _ = linux.close(self.file);
        const len = linux.pread(self.file, &self.buf, self.buf.len, 0);
        if (linux.errno(len) != .SUCCESS) return error.Unexpected;
        return self.buf[0..len];
    }

    fn descriptor(rc: usize) !i32 {
        if (linux.errno(rc) != .SUCCESS) return error.Unexpected;
        return @intCast(rc);
    }
};

fn endSpans(tp: *otel.sdk.trace.TracerProvider, count: usize) !void {
    const tracer = tp.tracer(.{ .name = "eng-8138" });
    for (0..count) |_| {
        const span = try tracer.startSpan(.empty(), "work", .{});
        span.end(null);
    }
}

test "a simple log processor reports the records it lost" {
    if (build_options.otel_disabled or builtin.os.tag != .linux) return error.SkipZigTest;
    var exporter: Rejecting = .{};
    var lp = try otel.sdk.logs.LoggerProvider.init(allocator, .{ .default_exporter = exporter.logs() });
    const logger = lp.logger(.{ .name = "eng-8138" });

    var stderr = try Stderr.capture();
    logger.emit(.{ .body = .{ .string = "one" } });
    const first = lp.forceFlush(1_000);
    const again = lp.forceFlush(1_000);
    logger.emit(.{ .body = .{ .string = "two" } });
    logger.emit(.{ .body = .{ .string = "three" } });
    const last = lp.forceFlush(1_000);
    lp.default_processor.?.processor().shutdown();
    lp.deinit();
    const output = try stderr.end();

    try std.testing.expectError(error.Rejected, first);
    // Reported already.
    try again;
    try std.testing.expectError(error.ExportFailed, last);
    // Not for every record, and not again when shut down twice.
    try std.testing.expectEqualStrings("[otel] (warn): log records not exported: 3, the last because of ExportFailed\n", output);
}

test "a simple span processor reports the spans it lost" {
    if (build_options.otel_disabled or builtin.os.tag != .linux) return error.SkipZigTest;
    var exporter: Rejecting = .{};
    var resource = otel.sdk.resource.Resource.init(allocator);
    defer resource.deinit();
    var ssp = exp.SimpleSpanProcessor.init(allocator, exporter.spans(), &resource);
    var tp = try otel.sdk.trace.TracerProvider.init(allocator, .{ .processors = &.{ssp.processor()} });

    var stderr = try Stderr.capture();
    const before = tp.forceFlush(1_000);
    endSpans(&tp, 2) catch {};
    const after = tp.forceFlush(1_000);
    tp.shutdown();
    tp.deinit();
    const output = try stderr.end();

    try before;
    try std.testing.expectError(error.Rejected, after);
    try std.testing.expectEqual(2, ssp.failures.count);
    try std.testing.expectEqualStrings("[otel] (warn): spans not exported: 2, the last because of Rejected\n", output);
}

test "shutdown of a batch processor names the number of lost spans once" {
    if (build_options.otel_disabled or builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]u32{ 0, 1 }) |workers| {
        var exporter: Rejecting = .{};
        var tp = try otel.sdk.trace.TracerProvider.init(allocator, .{
            .default_exporter = exporter.spans(),
            .bsp_options = .{ .schedule_delay_ms = 0, .async_workers = workers },
        });
        try endSpans(&tp, 3);
        var stderr = try Stderr.capture();
        tp.shutdown();
        tp.deinit();
        const output = try stderr.end();
        try std.testing.expectEqualStrings("[otel] (warn): spans not exported before shutdown: 3\n", output);
    }
}

fn rejectPartly(_: std.mem.Allocator, _: []const u8, _: []const u8, _: ?[]const u8, _: []const u8, _: []const u8, _: u64) anyerror!otel.exporters.otlp_http.TransportResult {
    return .{ .status = 200, .body = "\x0a\x02\x08\x02" };
}

test "shutdown names the number of spans that the collector rejected" {
    if (build_options.otel_disabled or builtin.os.tag != .linux) return error.SkipZigTest;
    var exporter = try otel.exporters.otlp_http.OtlpHttpExporter.init(allocator, .{ .endpoint = "http://collector.test:4318" });
    defer exporter.deinit();
    exporter.transport = .{ .custom = rejectPartly };
    var tp = try otel.sdk.trace.TracerProvider.init(allocator, .{ .default_exporter = exporter.spanExporter() });
    try endSpans(&tp, 3);
    var stderr = try Stderr.capture();
    const flushed = tp.forceFlush(20_000);
    tp.shutdown();
    tp.deinit();
    const output = try stderr.end();
    try flushed;
    try std.testing.expectEqualStrings("[otel] (warn): spans, data points or log records rejected by the OTLP collector: 2\n", output);
}
