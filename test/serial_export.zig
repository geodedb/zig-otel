// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// ENG-8277: no processor or reader calls Export of its exporter on two
// threads at once, and none blocks when an exporter produces telemetry itself.

const std = @import("std");
const builtin = @import("builtin");
const otel = @import("otel");
const build_options = @import("build_options");

const allocator = std.testing.allocator;
const exp = otel.sdk.exporter;
const time_limit = otel.internal.time_limit;
const Context = otel.api.context.Context;
const Tracer = otel.api.trace.Tracer;
const Logger = otel.api.logs.Logger;

const io = std.Io.Threaded.global_single_threaded.io();

/// Takes a while for each export and notices when two overlap.
const Watcher = struct {
    running: std.atomic.Value(u32) = .init(0),
    overlaps: std.atomic.Value(u32) = .init(0),
    /// Not atomic, so that the sanitizer notices as well.
    exports: u32 = 0,

    fn enter(self: *Watcher) void {
        if (self.running.fetchAdd(1, .acq_rel) > 0) _ = self.overlaps.fetchAdd(1, .acq_rel);
        self.exports += 1;
        pause(1);
        _ = self.running.fetchSub(1, .acq_rel);
    }

    fn exportSpans(ctx: ?*anyopaque, _: []const exp.SpanData) anyerror!exp.SpanExportResult {
        from(ctx).enter();
        return .success;
    }

    fn exportLogs(ctx: ?*anyopaque, _: []const exp.LogData) anyerror!exp.SpanExportResult {
        from(ctx).enter();
        return .success;
    }

    fn exportMetrics(ctx: ?*anyopaque, _: []const exp.MetricData) anyerror!exp.SpanExportResult {
        from(ctx).enter();
        return .success;
    }

    fn from(ctx: ?*anyopaque) *Watcher {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn spans(self: *Watcher) exp.SpanExporter {
        return .{ .ctx = self, .exportFn = exportSpans, .shutdownFn = noShutdown, .forceFlushFn = noFlush };
    }

    fn logs(self: *Watcher) exp.LogExporter {
        return .{ .ctx = self, .exportFn = exportLogs, .shutdownFn = noShutdown, .forceFlushFn = noFlush };
    }

    fn metrics(self: *Watcher) exp.MetricExporter {
        return .{ .ctx = self, .exportFn = exportMetrics, .shutdownFn = noShutdown, .forceFlushFn = noFlush };
    }
};

fn noShutdown(_: ?*anyopaque) void {}
fn noFlush(_: ?*anyopaque, _: u64) anyerror!void {}

fn pause(ms: u64) void {
    std.Io.sleep(io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

fn endSpans(tracer: Tracer, count: usize) void {
    for (0..count) |_| {
        const span = tracer.startSpan(Context.empty(), "work", .{}) catch return;
        span.end(null);
    }
}

fn emitLogs(logger: Logger, count: usize) void {
    for (0..count) |_| logger.emit(.{ .body = .{ .string = "line" } });
}

/// A tracer provider with a simple processor. Must not move.
const Spans = struct {
    resource: otel.sdk.resource.Resource,
    ssp: exp.SimpleSpanProcessor,
    tp: otel.sdk.trace.TracerProvider,

    fn init(self: *Spans, exporter: exp.SpanExporter) !void {
        self.resource = .init(allocator);
        self.ssp = .init(allocator, exporter, &self.resource);
        self.tp = try .init(allocator, .{ .processors = &.{self.ssp.processor()} });
    }

    fn deinit(self: *Spans) void {
        self.tp.deinit();
        self.resource.deinit();
    }

    fn tracer(self: *Spans) Tracer {
        return self.tp.tracer(.{ .name = "eng-8277" });
    }
};

const threads_count = 6;

test "a simple span processor exports one span at a time" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var watcher: Watcher = .{};
    var s: Spans = undefined;
    try s.init(watcher.spans());
    defer s.deinit();
    var threads: [threads_count]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, endSpans, .{ s.tracer(), 10 });
    for (threads) |t| t.join();
    try std.testing.expectEqual(0, watcher.overlaps.load(.acquire));
    try std.testing.expectEqual(threads_count * 10, watcher.exports);
}

test "a simple log processor exports one record at a time" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var watcher: Watcher = .{};
    var lp = try otel.sdk.logs.LoggerProvider.init(allocator, .{ .default_exporter = watcher.logs() });
    defer lp.deinit();
    var threads: [threads_count]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, emitLogs, .{ lp.logger(.{ .name = "eng-8277" }), 10 });
    for (threads) |t| t.join();
    try std.testing.expectEqual(0, watcher.overlaps.load(.acquire));
    try std.testing.expectEqual(threads_count * 10, watcher.exports);
}

fn flushMetrics(reader: *otel.sdk.periodic_metric_reader.PeriodicMetricReader, count: usize) void {
    for (0..count) |_| reader.forceFlush(60_000) catch {};
}

test "a metric reader without a thread exports once at a time" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var watcher: Watcher = .{};
    var mp = try otel.sdk.metrics.MeterProvider.init(allocator, .{});
    defer mp.deinit();
    const counter = try mp.meter(.{ .name = "eng-8277" }).counter(.{ .name = "work", .kind = .counter });
    counter.add(1, &.{});
    var reader = try otel.sdk.periodic_metric_reader.PeriodicMetricReader.init(allocator, &mp, watcher.metrics(), .{});
    defer reader.deinit();
    var threads: [threads_count]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, flushMetrics, .{ &reader, 10 });
    reader.shutdown();
    for (threads) |t| t.join();
    try std.testing.expectEqual(0, watcher.overlaps.load(.acquire));
}

/// Waits in its first export until released, or for the time limit.
const Gate = struct {
    entered: std.Io.Event = .unset,
    released: std.Io.Event = .unset,
    exports: std.atomic.Value(u32) = .init(0),

    fn exportAny(self: *Gate) anyerror!exp.SpanExportResult {
        self.entered.set(io);
        const backstop = time_limit.after(20_000);
        if (!time_limit.waitUntil(&self.released, backstop)) return error.Timeout;
        _ = self.exports.fetchAdd(1, .acq_rel);
        return .success;
    }

    fn exportSpans(ctx: ?*anyopaque, _: []const exp.SpanData) anyerror!exp.SpanExportResult {
        return @as(*Gate, @ptrCast(@alignCast(ctx.?))).exportAny();
    }

    fn exportLogs(ctx: ?*anyopaque, _: []const exp.LogData) anyerror!exp.SpanExportResult {
        return @as(*Gate, @ptrCast(@alignCast(ctx.?))).exportAny();
    }

    fn spans(self: *Gate) exp.SpanExporter {
        return .{ .ctx = self, .exportFn = exportSpans, .shutdownFn = noShutdown, .forceFlushFn = noFlush };
    }

    fn logs(self: *Gate) exp.LogExporter {
        return .{ .ctx = self, .exportFn = exportLogs, .shutdownFn = noShutdown, .forceFlushFn = noFlush };
    }
};

test "forceFlush of a simple processor waits for a running export within its limit" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var gate: Gate = .{};
    var s: Spans = undefined;
    try s.init(gate.spans());
    defer s.deinit();
    const producer = try std.Thread.spawn(.{}, endSpans, .{ s.tracer(), 1 });
    gate.entered.waitUncancelable(io);
    const early = s.tp.forceFlush(30);
    gate.released.set(io);
    const late = s.tp.forceFlush(20_000);
    const exported = gate.exports.load(.acquire);
    producer.join();
    try std.testing.expectError(error.ExportTimeout, early);
    try late;
    try std.testing.expectEqual(1, exported);
}

test "a thread that waits for its turn keeps to its own limit" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var gate: Gate = .{};
    var s: Spans = undefined;
    try s.init(gate.spans());
    defer s.deinit();
    const producer = try std.Thread.spawn(.{}, endSpans, .{ s.tracer(), 1 });
    gate.entered.waitUncancelable(io);
    {
        const scope = time_limit.start(30);
        defer scope.end();
        endSpans(s.tracer(), 1);
    }
    gate.released.set(io);
    producer.join();
    try std.testing.expectEqual(1, gate.exports.load(.acquire));
    try std.testing.expectEqual(1, s.ssp.failures.count);
    try std.testing.expectError(error.ExportTimeout, s.tp.forceFlush(20_000));
    // Do not warn at shutdown.
    s.ssp.failures.warned = true;
}

test "shutdown of a simple processor ends a running export and those that wait" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var gate: Gate = .{};
    var s: Spans = undefined;
    try s.init(gate.spans());
    defer s.deinit();
    s.ssp.failures.warned = true;
    var threads: [3]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, endSpans, .{ s.tracer(), 1 });
    while (s.ssp.serial.users.load(.acquire) < threads.len) pause(1);
    const limit = time_limit.after(10_000);
    {
        const scope = time_limit.start(50);
        defer scope.end();
        s.tp.shutdown();
    }
    const in_time = !time_limit.hasPassed(limit);
    // Nobody uses the exporter any more.
    const accounted = s.ssp.failures.count;
    for (threads) |t| t.join();
    try std.testing.expect(in_time);
    try std.testing.expectEqual(3, accounted);
    try std.testing.expectEqual(0, gate.exports.load(.acquire));
    // Every span is accounted for, and later ones are not exported.
    endSpans(s.tracer(), 1);
    try std.testing.expectEqual(0, gate.exports.load(.acquire));
    try std.testing.expectEqual(4, s.ssp.failures.count);
}

/// Exporters that produce telemetry themselves, for their own pipeline and
/// for the other one.
const Talkative = struct {
    tracer: ?Tracer = null,
    logger: ?Logger = null,
    flush: ?*otel.sdk.trace.TracerProvider = null,
    flushed: anyerror!void = {},
    exports: std.atomic.Value(u32) = .init(0),

    fn exportAny(self: *Talkative) anyerror!exp.SpanExportResult {
        _ = self.exports.fetchAdd(1, .acq_rel);
        if (self.tracer) |tracer| endSpans(tracer, 1);
        if (self.logger) |logger| emitLogs(logger, 1);
        if (self.flush) |tp| self.flushed = tp.forceFlush(200);
        return .success;
    }

    fn exportSpans(ctx: ?*anyopaque, _: []const exp.SpanData) anyerror!exp.SpanExportResult {
        return @as(*Talkative, @ptrCast(@alignCast(ctx.?))).exportAny();
    }

    fn exportLogs(ctx: ?*anyopaque, _: []const exp.LogData) anyerror!exp.SpanExportResult {
        return @as(*Talkative, @ptrCast(@alignCast(ctx.?))).exportAny();
    }

    fn spans(self: *Talkative) exp.SpanExporter {
        return .{ .ctx = self, .exportFn = exportSpans, .shutdownFn = noShutdown, .forceFlushFn = noFlush };
    }

    fn logs(self: *Talkative) exp.LogExporter {
        return .{ .ctx = self, .exportFn = exportLogs, .shutdownFn = noShutdown, .forceFlushFn = noFlush };
    }
};

test "exporters may produce telemetry for each other's processor" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    var span_exporter: Talkative = .{};
    var log_exporter: Talkative = .{};
    var s: Spans = undefined;
    try s.init(span_exporter.spans());
    defer s.deinit();
    var lp = try otel.sdk.logs.LoggerProvider.init(allocator, .{ .default_exporter = log_exporter.logs() });
    defer lp.deinit();
    const logger = lp.logger(.{ .name = "eng-8277" });
    span_exporter = .{ .tracer = s.tracer(), .logger = logger, .flush = &s.tp };
    log_exporter = .{ .tracer = s.tracer(), .logger = logger };
    if (builtin.single_threaded) {
        endSpans(s.tracer(), 10);
        emitLogs(logger, 10);
    } else {
        const a = try std.Thread.spawn(.{}, endSpans, .{ s.tracer(), 10 });
        const b = try std.Thread.spawn(.{}, emitLogs, .{ logger, 10 });
        a.join();
        b.join();
    }
    // What they produce is left out, or it would go on for ever.
    try std.testing.expectEqual(10, span_exporter.exports.load(.acquire));
    try std.testing.expectEqual(10, log_exporter.exports.load(.acquire));
    try std.testing.expectEqual(20, s.ssp.serial.suppressed.load(.acquire));
    try std.testing.expectError(error.CalledByExporter, span_exporter.flushed);
    try s.tp.forceFlush(20_000);
    try lp.forceFlush(20_000);
}

test "an exporter may end spans of its own batch processor" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    var exporter: Talkative = .{};
    var tp = try otel.sdk.trace.TracerProvider.init(allocator, .{
        .default_exporter = exporter.spans(),
        .bsp_options = .{ .max_export_batch_size = 1, .schedule_delay_ms = 0 },
    });
    defer tp.deinit();
    const tracer = tp.tracer(.{ .name = "eng-8277" });
    exporter.tracer = tracer;
    exporter.flush = &tp;
    endSpans(tracer, 1);
    // The new span waits in the queue.
    try std.testing.expectEqual(1, exporter.exports.load(.acquire));
    try std.testing.expectError(error.CalledByExporter, exporter.flushed);
    exporter.tracer = null;
    exporter.flush = null;
    try tp.forceFlush(20_000);
    try std.testing.expectEqual(2, exporter.exports.load(.acquire));
}
