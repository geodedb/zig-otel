// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// Asynchronous BatchSpanProcessor drain test.
//
// Gated on `-Dotel_use_devnw_pool=true`. The flag-off build still compiles
// this file (the compile-time gate skips at runtime via SkipZigTest), so
// `zig build test` always exercises the synchronous-drain code path
// described in `src/sdk/export.zig`.

const std = @import("std");
const otel = @import("otel");
const build_options = @import("build_options");

test "BatchSpanProcessor async drain exports all spans" {
    if (!build_options.use_devnw_pool) return error.SkipZigTest;

    var resource = try otel.sdk.resource.defaultResource(std.testing.allocator);
    defer resource.deinit();

    var rec = otel.exporters.in_memory.Recorder.init(std.testing.allocator);
    defer rec.deinit();

    const exporter = rec.spanExporter();
    var bsp = try otel.sdk.exporter.BatchSpanProcessor.init(std.testing.allocator, exporter, &resource, .{
        .max_queue_size = 4096,
        .max_export_batch_size = 64,
        .schedule_delay_ms = 5,
        .async_workers = 2, // activates DevNW thread-pool
    });
    defer bsp.deinit();

    const proc = bsp.processor();
    var tp = try otel.sdk.trace.TracerProvider.init(std.testing.allocator, .{
        .resource = &resource,
        .processors = &.{proc},
    });
    defer tp.deinit();

    const tracer = tp.tracer(.{ .name = "demo" });
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        const s = try tracer.startSpan(.empty(), "x", .{});
        s.end(null);
    }
    // The limit only ends a failing test: on a busy machine the workers may
    // not run for seconds.
    try bsp.processor().forceFlush(60_000);
    try std.testing.expectEqual(@as(usize, 200), rec.spans.items.len);
}

test "BatchSpanProcessor periodic timer drains under-batch queue" {
    if (!build_options.use_devnw_pool) return error.SkipZigTest;

    var resource = try otel.sdk.resource.defaultResource(std.testing.allocator);
    defer resource.deinit();

    var rec = otel.exporters.in_memory.Recorder.init(std.testing.allocator);
    defer rec.deinit();

    const exporter = rec.spanExporter();
    // Batch size 64 with only 5 spans — only the timer can flush
    // these. schedule_delay_ms = 10ms keeps the test under a second
    // even on a busy CI runner.
    var bsp = try otel.sdk.exporter.BatchSpanProcessor.init(std.testing.allocator, exporter, &resource, .{
        .max_queue_size = 4096,
        .max_export_batch_size = 64,
        .schedule_delay_ms = 10,
        .async_workers = 1,
    });
    defer bsp.deinit();

    const proc = bsp.processor();
    var tp = try otel.sdk.trace.TracerProvider.init(std.testing.allocator, .{
        .resource = &resource,
        .processors = &.{proc},
    });
    defer tp.deinit();

    const tracer = tp.tracer(.{ .name = "demo" });
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        const s = try tracer.startSpan(.empty(), "x", .{});
        s.end(null);
    }

    // Don't call forceFlush — the assertion is that the timer drained on
    // its own. The limit only ends a failing test: on a busy machine the
    // timer thread may not run for seconds.
    var spins: u32 = 0;
    while (recorded(bsp, &rec) < 5 and spins < 3000) : (spins += 1) {
        otel.internal.clock.sleepNs(20 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(usize, 5), recorded(bsp, &rec));
}

/// The timer's worker may be adding to the recorder, so not without the mutex
/// that is held during an export.
fn recorded(bsp: *otel.sdk.exporter.BatchSpanProcessor, rec: *const otel.exporters.in_memory.Recorder) usize {
    bsp.export_mutex.lock();
    defer bsp.export_mutex.unlock();
    return rec.spans.items.len;
}
