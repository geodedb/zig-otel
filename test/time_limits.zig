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

const io = std.Io.Threaded.global_single_threaded.io();

/// Behaves like an OTLP exporter whose collector does not answer.
const StuckExporter = struct {
    calls: std.atomic.Value(u32) = .init(0),
    exported: std.atomic.Value(usize) = .init(0),
    /// Calls that fail; those after them succeed.
    failures: u32 = std.math.maxInt(u32),
    failure: anyerror = error.Timeout,
    /// Let failing calls wait for the time limit of the caller first.
    waits: bool = false,
    /// After that, go on for a while and use the spans, which an exporter of
    /// a user may do.
    lingers: bool = false,
    /// Hold every call until the test sets this.
    gate: ?*std.Io.Event = null,
    ended: std.atomic.Value(u32) = .init(0),
    limited: std.atomic.Value(bool) = .init(false),
    entered: std.Io.Event = .unset,

    fn spans(self: *StuckExporter) exp.SpanExporter {
        return .{ .ctx = self, .exportFn = exportSpans, .shutdownFn = shutdown, .forceFlushFn = flush };
    }

    fn exportSpans(ctx: ?*anyopaque, items: []const exp.SpanData) anyerror!exp.SpanExportResult {
        const self: *StuckExporter = @ptrCast(@alignCast(ctx.?));
        self.entered.set(io);
        if (self.gate) |gate| _ = time_limit.waitUntil(gate, time_limit.after(20_000));
        if (self.calls.fetchAdd(1, .acq_rel) >= self.failures) {
            _ = self.exported.fetchAdd(items.len, .acq_rel);
            return .success;
        }
        if (self.waits) {
            var never: std.Io.Event = .unset;
            const backstop = time_limit.after(20_000);
            _ = time_limit.waitUntil(&never, time_limit.earliest(time_limit.current(), backstop));
            if (time_limit.hasPassed(backstop)) return error.NotLimited;
            if (self.lingers) {
                std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
                std.testing.expectEqualStrings("work", items[0].name) catch return error.SpanGone;
            }
        }
        if (time_limit.current() != .none) self.limited.store(true, .release);
        _ = self.ended.fetchAdd(1, .acq_rel);
        return self.failure;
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

fn bspOptions(workers: u32) exp.BatchSpanProcessorOptions {
    return .{ .max_export_batch_size = 100, .schedule_delay_ms = 0, .async_workers = workers };
}

/// A provider with three batches of one span in its queue.
fn threeBatches(exporter: *StuckExporter, workers: u32) !TracerProvider {
    var tp = try TracerProvider.init(allocator, .{
        .default_exporter = exporter.spans(),
        .bsp_options = bspOptions(workers),
    });
    errdefer tp.deinit();
    try endSpans(&tp, 3);
    tp.default_processor.batch.options.max_export_batch_size = 1;
    return tp;
}

/// Without waiting for the whole limit of a real shutdown.
fn shutdownWithin(tp: *TracerProvider, timeout_ms: u64) void {
    const scope = time_limit.start(timeout_ms);
    defer scope.end();
    tp.shutdown();
}

test "forceFlush passes its limit on and keeps the spans it did not reach" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    // On a busy machine a short limit can pass before the first export.
    for ([_]u64{ 50, 1_000, 10_000 }) |limit_ms| {
        var exporter: StuckExporter = .{ .waits = true };
        var tp = try threeBatches(&exporter, 0);
        defer tp.deinit();
        defer exporter.waits = false;
        try std.testing.expectError(error.ExportTimeout, tp.forceFlush(limit_ms));
        const calls = exporter.calls.load(.acquire);
        try std.testing.expectEqual(3 - calls, tp.default_processor.batch.queue.items.len);
        if (calls == 0) continue;
        try std.testing.expect(exporter.limited.load(.acquire));
        return std.testing.expectEqual(1, calls);
    }
    return error.NeverExported;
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

test "a timeout before shutdown does not stop the last export" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    for ([_]u32{ 0, 1 }) |workers| {
        var exporter: StuckExporter = .{ .failures = 1 };
        {
            var tp = try TracerProvider.init(allocator, .{ .default_exporter = exporter.spans(), .bsp_options = bspOptions(workers) });
            defer tp.deinit();
            try endSpans(&tp, 1);
            try std.testing.expectError(error.ExportTimeout, tp.forceFlush(20_000));
            try endSpans(&tp, 5);
        }
        try std.testing.expectEqual(5, exporter.exported.load(.acquire));
    }
}

test "shutdown brings forward the end of a running export" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    for ([_]u32{ 0, 1 }) |workers| {
        var exporter: StuckExporter = .{ .waits = true, .lingers = true };
        var tp = try TracerProvider.init(allocator, .{ .default_exporter = exporter.spans(), .bsp_options = bspOptions(workers) });
        tp.default_processor.batch.options.max_export_batch_size = 1;
        // Without the pool, the thread that ends a span exports it.
        const producer = try std.Thread.spawn(.{}, endOneSpan, .{&tp});
        exporter.entered.waitUncancelable(io);
        shutdownWithin(&tp, 100);
        // The spans may go now.
        const ended = exporter.ended.load(.acquire);
        producer.join();
        defer tp.deinit();
        try std.testing.expectEqual(1, ended);
        try std.testing.expect(exporter.limited.load(.acquire));
    }
}

fn endOneSpan(tp: *TracerProvider) void {
    endSpans(tp, 1) catch unreachable;
}

test "a processor is freed only after the threads that end spans have left it" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    for (0..20) |round| {
        var exporter: StuckExporter = .{ .waits = true };
        // Its memory is unmapped when freed, so that a late access crashes.
        var tp = try TracerProvider.init(std.heap.page_allocator, .{
            .default_exporter = exporter.spans(),
            .bsp_options = bspOptions(@intCast(round % 2)),
        });
        tp.default_processor.batch.options.max_export_batch_size = 1;
        var producers: [3]std.Thread = undefined;
        // One exports, and the others wait for it with a span in the queue.
        const tracer = tp.tracer(.{ .name = "eng-8138" });
        for (&producers) |*producer| {
            const span = try tracer.startSpan(Context.empty(), "work", .{});
            producer.* = try std.Thread.spawn(.{}, otel.api.trace.Span.end, .{ span, null });
        }
        exporter.entered.waitUncancelable(io);
        while (queued(tp.default_processor.batch) < 2) std.Thread.yield() catch {};
        shutdownWithin(&tp, 1);
        tp.deinit();
        for (producers) |producer| producer.join();
    }
}

/// The generator of the SDK is not safe for several threads (ENG-8165).
const CountingIds = struct {
    last: std.atomic.Value(u64) = .init(0),

    fn generator(self: *CountingIds) otel.internal.id.IdGenerator {
        return .{ .ctx = self, .nextTraceIdFn = traceId, .nextSpanIdFn = spanId };
    }

    fn next(ctx: ?*anyopaque) [8]u8 {
        const self: *CountingIds = @ptrCast(@alignCast(ctx.?));
        return std.mem.toBytes(self.last.fetchAdd(1, .monotonic) + 1);
    }

    fn traceId(ctx: ?*anyopaque) otel.internal.id.TraceId {
        return .{ .bytes = next(ctx) ++ [_]u8{1} ** 8 };
    }

    fn spanId(ctx: ?*anyopaque) otel.internal.id.SpanId {
        return .{ .bytes = next(ctx) };
    }
};

/// A thread that uses a provider without a pause, until told to stop or the
/// test has failed.
const Restless = struct {
    tp: *TracerProvider,
    limit: std.Io.Timeout,
    stop: std.atomic.Value(bool) = .init(false),

    fn done(self: *Restless) bool {
        return self.stop.load(.acquire) or time_limit.hasPassed(self.limit);
    }

    fn endSpansForEver(self: *Restless) void {
        while (!self.done()) endSpans(self.tp, 10) catch return;
    }

    fn flushForEver(self: *Restless) void {
        while (!self.done()) self.tp.forceFlush(20_000) catch {};
    }
};

test "shutdown ends while other threads go on ending spans and flushing" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    for ([_]u32{ 0, 2 }) |workers| {
        var exporter: StuckExporter = .{ .failures = 0 };
        var ids: CountingIds = .{};
        var tp = try TracerProvider.init(allocator, .{
            .default_exporter = exporter.spans(),
            .bsp_options = .{ .max_export_batch_size = 8, .schedule_delay_ms = 0, .async_workers = workers },
            .id_generator = ids.generator(),
        });
        defer tp.deinit();
        var restless: Restless = .{ .tp = &tp, .limit = time_limit.after(30_000) };
        var threads: [18]std.Thread = undefined;
        for (&threads, 0..) |*thread, i| {
            const run: *const fn (*Restless) void = if (i < 2) Restless.flushForEver else Restless.endSpansForEver;
            thread.* = try std.Thread.spawn(.{}, struct {
                fn call(f: *const fn (*Restless) void, r: *Restless) void {
                    f(r);
                }
            }.call, .{ run, &restless });
        }
        exporter.entered.waitUncancelable(io);
        tp.shutdown();
        const ended = !time_limit.hasPassed(restless.limit);
        restless.stop.store(true, .release);
        for (threads) |thread| thread.join();
        try std.testing.expect(ended);
        try std.testing.expectEqual(0, tp.default_processor.batch.queue.items.len);
    }
}

/// Takes its time before it accepts a span back.
const SlowRecycler = struct {
    entered: std.Io.Event = .unset,
    returned: std.atomic.Value(bool) = .init(false),

    fn take(ctx: *anyopaque, _: *otel.api.trace.SpanState) bool {
        const self: *SlowRecycler = @ptrCast(@alignCast(ctx));
        self.entered.set(io);
        std.Io.sleep(io, .fromMilliseconds(100), .awake) catch {};
        self.returned.store(true, .release);
        return false;
    }
};

test "shutdown waits until the spans of a running export are given back" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var exporter: StuckExporter = .{ .failures = 0 };
    var tp = try TracerProvider.init(allocator, .{ .default_exporter = exporter.spans(), .bsp_options = bspOptions(0) });
    defer tp.deinit();
    tp.default_processor.batch.options.max_export_batch_size = 1;
    var recycler: SlowRecycler = .{};
    const span = try tp.tracer(.{ .name = "eng-8138" }).startSpan(Context.empty(), "work", .{});
    span.state.?.recycler = .{ .ctx = &recycler, .returnFn = SlowRecycler.take };
    const producer = try std.Thread.spawn(.{}, otel.api.trace.Span.end, .{ span, null });
    recycler.entered.waitUncancelable(io);
    tp.shutdown();
    const returned = recycler.returned.load(.acquire);
    producer.join();
    try std.testing.expect(returned);
}

test "only deinit waits for a thread whose span was dropped" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var exporter: StuckExporter = .{ .failures = 0 };
    var tp = try TracerProvider.init(allocator, .{ .default_exporter = exporter.spans(), .bsp_options = bspOptions(0) });
    var recycler: SlowRecycler = .{};
    const span = try tp.tracer(.{ .name = "eng-8138" }).startSpan(Context.empty(), "work", .{});
    span.state.?.recycler = .{ .ctx = &recycler, .returnFn = SlowRecycler.take };
    tp.shutdown();
    const producer = try std.Thread.spawn(.{}, otel.api.trace.Span.end, .{ span, null });
    recycler.entered.waitUncancelable(io);
    tp.deinit();
    const returned = recycler.returned.load(.acquire);
    producer.join();
    try std.testing.expect(returned);
}

test "forceFlush leaves the queue to a shutdown that is running" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    for ([_]u32{ 0, 1 }) |workers| {
        // The gate keeps the shutdown in its first export, however slow the
        // machine is, until forceFlush has returned.
        var gate: std.Io.Event = .unset;
        var exporter: StuckExporter = .{ .gate = &gate };
        var tp = try threeBatches(&exporter, workers);
        defer tp.deinit();
        const thread = try std.Thread.spawn(.{}, TracerProvider.shutdown, .{&tp});
        const entered = time_limit.waitUntil(&exporter.entered, time_limit.after(20_000));
        const flushed = tp.forceFlush(20_000);
        gate.set(io);
        thread.join();
        try std.testing.expect(entered);
        try std.testing.expectError(error.ShutdownInProgress, flushed);
        // Nothing is left.
        try tp.forceFlush(20_000);
    }
}

test "forceFlush does not call the last batch of a shutdown exported" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    for ([_]u32{ 0, 1 }) |workers| {
        var exporter: StuckExporter = .{ .waits = true };
        var tp = try TracerProvider.init(allocator, .{
            .default_exporter = exporter.spans(),
            .bsp_options = bspOptions(workers),
        });
        defer tp.deinit();
        // The queue is empty while they are exported.
        try endSpans(&tp, 3);
        const thread = try std.Thread.spawn(.{}, shutdownWithin, .{ &tp, 500 });
        exporter.entered.waitUncancelable(io);
        const flushed = tp.forceFlush(20_000);
        thread.join();
        try std.testing.expectError(error.ShutdownInProgress, flushed);
        try tp.forceFlush(20_000);
    }
}

fn queued(bsp: *exp.BatchSpanProcessor) usize {
    bsp.mutex.lock();
    defer bsp.mutex.unlock();
    return bsp.queue.items.len;
}

test "shutdown leaves no span in a processor of the caller" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    for ([_]u32{ 0, 1 }) |workers| {
        var exporter: StuckExporter = .{};
        var resource = otel.sdk.resource.Resource.init(allocator);
        defer resource.deinit();
        const bsp = try exp.BatchSpanProcessor.init(allocator, exporter.spans(), &resource, bspOptions(workers));
        defer bsp.deinit();
        // Its memory is unmapped when freed, so that a late access crashes.
        var tp = try TracerProvider.init(std.heap.page_allocator, .{ .processors = &.{bsp.processor()} });
        defer tp.deinit();
        try endSpans(&tp, 3);
        bsp.options.max_export_batch_size = 1;
        tp.shutdown();
        try std.testing.expectEqual(0, bsp.queue.items.len);
        try std.testing.expectEqual(3, bsp.dropped);
        // Nobody would export this one. It would stay in the queue, which is
        // not full, if it were accepted.
        bsp.options.max_export_batch_size = 100;
        try endSpans(&tp, 1);
        try std.testing.expectEqual(0, bsp.queue.items.len);
        try std.testing.expectEqual(4, bsp.dropped);
    }
}

test "forceFlush waits for a running export and keeps the queue if that takes too long" {
    if (build_options.otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    for ([_]u32{ 0, 1 }) |workers| {
        var exporter: StuckExporter = .{ .waits = true, .failures = 1 };
        var tp = try TracerProvider.init(allocator, .{ .default_exporter = exporter.spans(), .bsp_options = bspOptions(workers) });
        const bsp = tp.default_processor.batch;
        bsp.options.max_export_batch_size = 1;
        const producer = try std.Thread.spawn(.{}, endOneSpan, .{&tp});
        exporter.entered.waitUncancelable(io);
        // Nothing is queued, but the span is not exported yet either.
        try std.testing.expectError(error.ExportTimeout, tp.forceFlush(50));
        bsp.options.max_export_batch_size = 100;
        try endSpans(&tp, 2);
        try std.testing.expectError(error.ExportTimeout, tp.forceFlush(50));
        try std.testing.expectEqual(2, bsp.queue.items.len);
        shutdownWithin(&tp, 100);
        producer.join();
        tp.deinit();
    }
}

test "forceFlush reports exports that failed" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    for ([_]u32{ 0, 1 }) |workers| {
        var exporter: StuckExporter = .{ .failures = 2, .failure = error.Rejected };
        var tp = try threeBatches(&exporter, workers);
        defer tp.deinit();
        try std.testing.expectError(error.Rejected, tp.forceFlush(20_000));
        // One rejected batch does not stop the others.
        try std.testing.expectEqual(1, exporter.exported.load(.acquire));
        try std.testing.expectEqual(2, tp.default_processor.batch.dropped);
        try tp.forceFlush(20_000);
    }
}

const FlushedProcessor = struct {
    flushes: u32 = 0,

    fn processor(self: *FlushedProcessor) exp.SpanProcessor {
        return .{ .ctx = self, .onEndFn = onEnd, .forceFlushFn = flush, .shutdownFn = shutdown };
    }

    fn onEnd(_: ?*anyopaque, _: *otel.api.trace.SpanState) void {}
    fn shutdown(_: ?*anyopaque) void {}

    fn flush(ctx: ?*anyopaque, _: u64) anyerror!void {
        const self: *FlushedProcessor = @ptrCast(@alignCast(ctx.?));
        self.flushes += 1;
        return error.Rejected;
    }
};

test "forceFlush reaches the processors behind one that fails" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    var first: FlushedProcessor = .{};
    var second: FlushedProcessor = .{};
    var tp = try TracerProvider.init(allocator, .{ .processors = &.{ first.processor(), second.processor() } });
    defer tp.deinit();
    try std.testing.expectError(error.Rejected, tp.forceFlush(1_000));
    try std.testing.expectEqual(1, second.flushes);
}

test "forceFlush and shutdown are shorter than the timeout of a silent collector" {
    if (build_options.otel_disabled or !build_options.use_devnw_tls or builtin.single_threaded) return error.SkipZigTest;
    var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()});
    for ([_]u32{ 0, 1 }) |workers| {
        // Longer than the test may take.
        var exporter = try otel.exporters.otlp_http.OtlpHttpExporter.init(allocator, .{
            .endpoint = endpoint,
            .allow_loopback = true,
            .timeout_ms = std.time.ms_per_hour,
        });
        defer exporter.deinit();
        exporter.io = io;
        var tp = try TracerProvider.init(allocator, .{ .default_exporter = exporter.spanExporter(), .bsp_options = bspOptions(workers) });
        defer tp.deinit();
        defer shutdownWithin(&tp, 200);
        try endSpans(&tp, 1);
        try std.testing.expectError(error.ExportTimeout, tp.forceFlush(100));
    }
}
