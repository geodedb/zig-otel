// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// GAP-PERIODIC-METRIC-READER (#29) regression coverage.
//
// Pins:
//   1. Interval-driven export — without any flush, collect cycles keep
//      arriving at the exporter.
//   2. Force-flush — synchronous trigger, exporter sees the request
//      land before the call returns.
//   3. Shutdown promptness — `shutdown()` returns in <100ms even when
//      the configured interval is 60s. Hard SLA for graceful service
//      stop.
//   4. Observable-instrument integration — register an observable
//      counter, run the reader, the exporter receives the recorded
//      points (covers GAP-OBSERVABLE-INSTRUMENTS × periodic-reader
//      end-to-end).

const std = @import("std");
const builtin = @import("builtin");
const otel = @import("otel");

const sdk_metrics = otel.sdk.metrics;
const sdk_resource = otel.sdk.resource;
const periodic_reader = otel.sdk.periodic_metric_reader;
const api_metrics = otel.api.metrics;
const attrs = otel.internal.attributes;
const exp = otel.sdk.exporter;
const in_memory = otel.exporters.in_memory;

// ---- Counting exporter helper ----
//
// The in-memory recorder counts records but doesn't surface a "cycle
// count" directly. Wrap it with our own counter so tests can assert on
// the number of `exportMetrics` calls (one per collect cycle).

const CountingExporter = struct {
    cycles: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    last_int_value: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    /// Set when `cycles` reaches this number.
    awaited_cycles: u32 = 3,
    awaited_seen: std.Io.Event = .unset,

    pub fn metricExporter(self: *CountingExporter) exp.MetricExporter {
        return .{
            .ctx = self,
            .exportFn = expFn,
            .shutdownFn = shutdownFn,
            .forceFlushFn = forceFlushFn,
        };
    }

    fn expFn(ctx: ?*anyopaque, items: []const exp.MetricData) anyerror!exp.SpanExportResult {
        const self: *CountingExporter = @ptrCast(@alignCast(ctx.?));
        const cycle = self.cycles.fetchAdd(1, .acq_rel) + 1;
        defer if (cycle == self.awaited_cycles) self.awaited_seen.set(testIo());
        if (items.len > 0 and items[0].points.len > 0) {
            switch (items[0].points[0].value) {
                .number => |n| switch (n) {
                    .int => |i| self.last_int_value.store(i, .release),
                    .double => {},
                },
                .histogram => {},
            }
        }
        return .success;
    }

    fn shutdownFn(_: ?*anyopaque) void {}
    fn forceFlushFn(_: ?*anyopaque, _: u64) anyerror!void {}
};

fn testIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

// ---- Failing exporter helper (QN-NEW-5) ----
//
// exportMetrics always returns an error so the reader's export-failure
// surfacing can be exercised deterministically via the inline path.

const FailingExporter = struct {
    calls: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn metricExporter(self: *FailingExporter) exp.MetricExporter {
        return .{
            .ctx = self,
            .exportFn = expFn,
            .shutdownFn = shutdownFn,
            .forceFlushFn = forceFlushFn,
        };
    }

    fn expFn(ctx: ?*anyopaque, _: []const exp.MetricData) anyerror!exp.SpanExportResult {
        const self: *FailingExporter = @ptrCast(@alignCast(ctx.?));
        _ = self.calls.fetchAdd(1, .acq_rel);
        return error.ExportRejected;
    }

    fn shutdownFn(_: ?*anyopaque) void {}
    fn forceFlushFn(_: ?*anyopaque, _: u64) anyerror!void {}
};

// ---- Test 0: forceFlush surfaces export failure (QN-NEW-5) ----

test "PeriodicMetricReader: forceFlush surfaces export failure (inline)" {
    if (@import("build_options").otel_disabled) return error.SkipZigTest;
    var resource = try sdk_resource.defaultResource(std.testing.allocator);
    defer resource.deinit();
    var mp = try sdk_metrics.MeterProvider.init(std.testing.allocator, .{ .resource = &resource });
    defer mp.deinit();

    const m = mp.meter(.{ .name = "periodic.test" });
    const c = try m.counter(.{ .name = "events", .kind = .counter });
    c.add(1, &.{}); // ensure collect emits a snapshot so export is attempted

    var fe = FailingExporter{};
    var reader = try periodic_reader.PeriodicMetricReader.init(
        std.testing.allocator,
        &mp,
        fe.metricExporter(),
        .{ .export_interval_ms = 60_000, .export_timeout_ms = 1_000 },
    );
    defer reader.deinit();

    // Deterministic inline path (no start()): the export failure must be
    // surfaced rather than silently swallowed.
    try std.testing.expectError(error.ExportRejected, reader.forceFlush(1_000));

    // The exporter was actually invoked, and the failure was recorded.
    try std.testing.expect(fe.calls.load(.acquire) >= 1);
    try std.testing.expect(reader.failed_exports >= 1);
    try std.testing.expectEqual(@as(?anyerror, error.ExportRejected), reader.last_export_error);
}

test "PeriodicMetricReader: forceFlush surfaces export failure (threaded)" {
    if (@import("build_options").otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var resource = try sdk_resource.defaultResource(std.testing.allocator);
    defer resource.deinit();
    var mp = try sdk_metrics.MeterProvider.init(std.testing.allocator, .{ .resource = &resource });
    defer mp.deinit();

    const m = mp.meter(.{ .name = "periodic.test" });
    const c = try m.counter(.{ .name = "events", .kind = .counter });
    c.add(1, &.{});

    var fe = FailingExporter{};
    var reader = try periodic_reader.PeriodicMetricReader.init(
        std.testing.allocator,
        &mp,
        fe.metricExporter(),
        // Long interval so only forceFlush drives a cycle; the worker
        // thread runs the failing export and bumps the completion seq.
        .{ .export_interval_ms = 60_000, .export_timeout_ms = 1_000 },
    );
    defer reader.deinit();

    try reader.start();
    // The started-thread path must surface the worker's export failure,
    // not silently report success.
    try std.testing.expectError(error.ExportRejected, reader.forceFlush(2_000));
    try std.testing.expect(reader.failed_exports >= 1);
}

// ---- Test 1: interval-driven export ----

test "PeriodicMetricReader: interval drives multiple exports" {
    if (@import("build_options").otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var resource = try sdk_resource.defaultResource(std.testing.allocator);
    defer resource.deinit();
    var mp = try sdk_metrics.MeterProvider.init(std.testing.allocator, .{ .resource = &resource });
    defer mp.deinit();

    const m = mp.meter(.{ .name = "periodic.test" });
    const c = try m.counter(.{ .name = "events", .kind = .counter });
    c.add(1, &.{}); // ensure at least one point exists so collect emits something

    var ce = CountingExporter{};
    var reader = try periodic_reader.PeriodicMetricReader.init(
        std.testing.allocator,
        &mp,
        ce.metricExporter(),
        .{ .export_interval_ms = 5, .export_timeout_ms = 1_000 },
    );
    defer reader.deinit();

    try reader.start();
    // Wait for the third export itself instead of counting what arrived in
    // a fixed time, which depends on how busy the machine is. Nothing calls
    // forceFlush, and shutdown (which exports once more) comes later, so
    // only the interval can get there. The limit bounds a broken reader.
    try ce.awaited_seen.waitTimeout(testIo(), .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } });
}

// ---- Test 2: force-flush synchronously runs a cycle ----

test "PeriodicMetricReader: forceFlush runs a cycle synchronously" {
    if (@import("build_options").otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var resource = try sdk_resource.defaultResource(std.testing.allocator);
    defer resource.deinit();
    var mp = try sdk_metrics.MeterProvider.init(std.testing.allocator, .{ .resource = &resource });
    defer mp.deinit();

    const m = mp.meter(.{ .name = "periodic.test" });
    const c = try m.counter(.{ .name = "events", .kind = .counter });
    c.add(7, &.{});

    var ce = CountingExporter{};
    var reader = try periodic_reader.PeriodicMetricReader.init(
        std.testing.allocator,
        &mp,
        ce.metricExporter(),
        // 60s interval — only forceFlush should drive an export within
        // the test budget.
        .{ .export_interval_ms = 60_000, .export_timeout_ms = 1_000 },
    );
    defer reader.deinit();

    try reader.start();
    try reader.forceFlush(2_000);
    // forceFlush must have drained the cycle synchronously.
    try std.testing.expect(ce.cycles.load(.acquire) >= 1);
    try std.testing.expectEqual(@as(i64, 7), ce.last_int_value.load(.acquire));
}

// ---- Test 3: prompt shutdown ----

test "PeriodicMetricReader: shutdown is prompt even with long interval" {
    if (@import("build_options").otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var resource = try sdk_resource.defaultResource(std.testing.allocator);
    defer resource.deinit();
    var mp = try sdk_metrics.MeterProvider.init(std.testing.allocator, .{ .resource = &resource });
    defer mp.deinit();

    var ce = CountingExporter{};
    var reader = try periodic_reader.PeriodicMetricReader.init(
        std.testing.allocator,
        &mp,
        ce.metricExporter(),
        // 60s interval — shutdown must NOT wait for the next tick.
        .{ .export_interval_ms = 60_000, .export_timeout_ms = 1_000 },
    );
    defer reader.deinit();

    try reader.start();
    // Give the thread a moment to enter its sleep.
    otel.internal.clock.sleepNs(20 * std.time.ns_per_ms);

    const start_ns: u64 = otel.internal.clock.unixNanoNow();
    reader.shutdown();
    const end_ns: u64 = otel.internal.clock.unixNanoNow();
    const elapsed_ns: u64 = if (end_ns > start_ns) end_ns - start_ns else 0;
    const elapsed_ms: u64 = elapsed_ns / std.time.ns_per_ms;

    // <100ms target. CI machines vary; allow up to 500ms before failing
    // outright (catches the regression where shutdown waits the full
    // interval).
    try std.testing.expect(elapsed_ms < 500);
}

// ---- Test 4: observable counter via periodic reader ----

const ObsCtx = struct {
    value: std.atomic.Value(i64) = std.atomic.Value(i64).init(100),
};

fn obsCb(user_ctx: ?*anyopaque, observer: api_metrics.Observer) anyerror!void {
    const ctx: *ObsCtx = @ptrCast(@alignCast(user_ctx.?));
    observer.observeInt(ctx.value.load(.acquire), &.{});
}

test "PeriodicMetricReader: observable counter exported on cycle" {
    if (@import("build_options").otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var resource = try sdk_resource.defaultResource(std.testing.allocator);
    defer resource.deinit();
    var mp = try sdk_metrics.MeterProvider.init(std.testing.allocator, .{ .resource = &resource });
    defer mp.deinit();

    const m = mp.meter(.{ .name = "periodic.test" });
    var obs_ctx = ObsCtx{};
    const oc = try m.createObservableCounter(
        .{ .name = "queue.depth", .kind = .observable_counter },
        obsCb,
        @ptrCast(&obs_ctx),
    );
    _ = oc;

    var ce = CountingExporter{};
    var reader = try periodic_reader.PeriodicMetricReader.init(
        std.testing.allocator,
        &mp,
        ce.metricExporter(),
        .{ .export_interval_ms = 30, .export_timeout_ms = 1_000 },
    );
    defer reader.deinit();

    try reader.start();
    obs_ctx.value.store(100, .release);
    otel.internal.clock.sleepNs(80 * std.time.ns_per_ms);
    obs_ctx.value.store(250, .release);
    try reader.forceFlush(1_000);
    reader.shutdown();

    // After the final force-flush the exporter should observe the
    // updated value.
    try std.testing.expectEqual(@as(i64, 250), ce.last_int_value.load(.acquire));
    try std.testing.expect(ce.cycles.load(.acquire) >= 1);
}

// ---- Test 5: forceFlush before start runs inline ----

test "PeriodicMetricReader: forceFlush before start runs inline" {
    if (@import("build_options").otel_disabled) return error.SkipZigTest;
    var resource = try sdk_resource.defaultResource(std.testing.allocator);
    defer resource.deinit();
    var mp = try sdk_metrics.MeterProvider.init(std.testing.allocator, .{ .resource = &resource });
    defer mp.deinit();

    const m = mp.meter(.{ .name = "periodic.test" });
    const c = try m.counter(.{ .name = "events", .kind = .counter });
    c.add(13, &.{});

    var ce = CountingExporter{};
    var reader = try periodic_reader.PeriodicMetricReader.init(
        std.testing.allocator,
        &mp,
        ce.metricExporter(),
        .{ .export_interval_ms = 60_000, .export_timeout_ms = 1_000 },
    );
    defer reader.deinit();

    // No start() — forceFlush should still drain on the caller's thread.
    try reader.forceFlush(1_000);
    try std.testing.expectEqual(@as(i64, 13), ce.last_int_value.load(.acquire));
    try std.testing.expect(ce.cycles.load(.acquire) >= 1);
}

// ---- Test 6: lifecycle uses in-memory exporter for end-to-end shape ----

test "PeriodicMetricReader: in-memory exporter receives metrics" {
    if (@import("build_options").otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var resource = try sdk_resource.defaultResource(std.testing.allocator);
    defer resource.deinit();
    var mp = try sdk_metrics.MeterProvider.init(std.testing.allocator, .{ .resource = &resource });
    defer mp.deinit();

    var rec = in_memory.Recorder.init(std.testing.allocator);
    defer rec.deinit();

    const m = mp.meter(.{ .name = "periodic.test" });
    const c = try m.counter(.{ .name = "events", .kind = .counter });
    c.add(3, &.{});
    c.add(4, &.{});

    var reader = try periodic_reader.PeriodicMetricReader.init(
        std.testing.allocator,
        &mp,
        rec.metricExporter(),
        .{ .export_interval_ms = 60_000, .export_timeout_ms = 1_000 },
    );
    defer reader.deinit();

    try reader.start();
    try reader.forceFlush(1_000);
    reader.shutdown();

    try std.testing.expect(rec.metrics.items.len >= 1);
    try std.testing.expectEqualStrings("events", rec.metrics.items[0].name);
    try std.testing.expectEqual(@as(?i64, 7), rec.metrics.items[0].int_value);
}

// ---- Test 7: idempotent shutdown (ported from dead inline src test, QN-NEW-7) ----
//
// `shutdown()` on a never-started reader, called twice, must be a no-op
// the second time (no panic / double-free). Previously asserted only by a
// dead inline `test {}` in src/sdk/periodic_metric_reader.zig that the
// build never executed; ported here so it actually runs.

test "PeriodicMetricReader: idempotent shutdown" {
    if (@import("build_options").otel_disabled) return error.SkipZigTest;
    var resource = try sdk_resource.defaultResource(std.testing.allocator);
    defer resource.deinit();
    var mp = try sdk_metrics.MeterProvider.init(std.testing.allocator, .{ .resource = &resource });
    defer mp.deinit();

    var rec = in_memory.Recorder.init(std.testing.allocator);
    defer rec.deinit();

    var reader = try periodic_reader.PeriodicMetricReader.init(
        std.testing.allocator,
        &mp,
        rec.metricExporter(),
        .{ .export_interval_ms = 1_000_000, .export_timeout_ms = 1_000 },
    );
    reader.shutdown();
    reader.shutdown(); // double-shutdown is a no-op.
}

test "PeriodicMetricReader: a failed start can be repeated" {
    // Without libc the stack is mapped directly, so an impossible size makes
    // the thread fail to start.
    if (builtin.os.tag != .linux or builtin.link_libc or builtin.single_threaded) return error.SkipZigTest;
    var mp = try otel.sdk.metrics.MeterProvider.init(std.testing.allocator, .{});
    defer mp.deinit();
    const counter = try mp.meter(.{ .name = "restart" }).counter(.{ .name = "work", .kind = .counter });
    counter.add(1, &.{});
    var ce: CountingExporter = .{};
    var reader = try otel.sdk.periodic_metric_reader.PeriodicMetricReader.init(
        std.testing.allocator,
        &mp,
        ce.metricExporter(),
        .{ .export_interval_ms = 5 },
    );
    defer reader.deinit();

    reader.stack_size = 1 << 47;
    try std.testing.expect(std.meta.isError(reader.start()));
    reader.stack_size = std.Thread.SpawnConfig.default_stack_size;
    try reader.start();
    try ce.awaited_seen.waitTimeout(testIo(), .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } });
}

/// Its first export runs into a timeout, but only once shutdown has begun.
const TimingOutExporter = struct {
    reader: *otel.sdk.periodic_metric_reader.PeriodicMetricReader = undefined,
    entered: std.Io.Event = .unset,
    calls: std.atomic.Value(u32) = .init(0),

    fn metricExporter(self: *TimingOutExporter) exp.MetricExporter {
        return .{
            .ctx = self,
            .exportFn = exportMetrics,
            .shutdownFn = CountingExporter.shutdownFn,
            .forceFlushFn = CountingExporter.forceFlushFn,
        };
    }

    fn exportMetrics(ctx: ?*anyopaque, _: []const exp.MetricData) anyerror!exp.SpanExportResult {
        const self: *TimingOutExporter = @ptrCast(@alignCast(ctx.?));
        if (self.calls.fetchAdd(1, .acq_rel) > 0) return .success;
        self.entered.set(testIo());
        while (!self.reader.shutdown_requested.load(.acquire)) {
            try std.Io.sleep(testIo(), .fromMilliseconds(1), .awake);
        }
        return error.Timeout;
    }
};

test "PeriodicMetricReader: shutdown does not wait again for a collector that does not answer" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var mp = try otel.sdk.metrics.MeterProvider.init(std.testing.allocator, .{});
    defer mp.deinit();
    const counter = try mp.meter(.{ .name = "slow" }).counter(.{ .name = "work", .kind = .counter });
    counter.add(1, &.{});
    var exporter: TimingOutExporter = .{};
    var reader = try otel.sdk.periodic_metric_reader.PeriodicMetricReader.init(
        std.testing.allocator,
        &mp,
        exporter.metricExporter(),
        .{ .export_interval_ms = 1 },
    );
    defer reader.deinit();
    exporter.reader = &reader;
    try reader.start();
    exporter.entered.waitUncancelable(testIo());
    reader.shutdown();
    try std.testing.expectEqual(1, exporter.calls.load(.acquire));
}

/// Waits in its first export until shutdown limits it, and then either uses
/// up that limit or succeeds.
const SlowExporter = struct {
    times_out: bool,
    calls: u32 = 0,
    entered: std.Io.Event = .unset,
    left_after_first_ns: u64 = 0,
    left_at_last_ns: u64 = 0,

    fn metricExporter(self: *SlowExporter) exp.MetricExporter {
        return .{ .ctx = self, .exportFn = expFn, .shutdownFn = shutdownFn, .forceFlushFn = forceFlushFn };
    }

    // Never on two threads at once.
    fn expFn(ctx: ?*anyopaque, _: []const exp.MetricData) anyerror!exp.SpanExportResult {
        const time_limit = otel.internal.time_limit;
        const self: *SlowExporter = @ptrCast(@alignCast(ctx.?));
        self.calls += 1;
        if (self.calls > 1) {
            self.left_at_last_ns = time_limit.remainingNs(time_limit.current());
            return .success;
        }
        self.entered.set(testIo());
        const backstop = time_limit.after(20_000);
        while (time_limit.current() == .none) {
            if (time_limit.hasPassed(backstop)) return error.NotLimited;
            _ = time_limit.sleep(std.time.ns_per_ms);
        }
        if (self.times_out) {
            _ = time_limit.sleep(20 * std.time.ns_per_s);
            return error.Timeout;
        }
        // More than a loaded machine delays the start of the last export.
        _ = time_limit.sleep(500 * std.time.ns_per_ms);
        self.left_after_first_ns = time_limit.remainingNs(time_limit.current());
        return .success;
    }

    fn shutdownFn(_: ?*anyopaque) void {}
    fn forceFlushFn(_: ?*anyopaque, _: u64) anyerror!void {}
};

fn shutdownDuringExport(exporter: *SlowExporter, timeout_ms: ?u64) !?anyerror {
    var mp = try sdk_metrics.MeterProvider.init(std.testing.allocator, .{});
    defer mp.deinit();
    const counter = try mp.meter(.{ .name = "slow" }).counter(.{ .name = "work", .kind = .counter });
    counter.add(1, &.{});
    var reader = try periodic_reader.PeriodicMetricReader.init(
        std.testing.allocator,
        &mp,
        exporter.metricExporter(),
        .{ .export_interval_ms = 5 },
    );
    defer reader.deinit();
    try reader.start();
    exporter.entered.waitUncancelable(testIo());
    const scope = if (timeout_ms) |ms| otel.internal.time_limit.start(ms) else null;
    defer if (scope) |s| s.end();
    reader.shutdown();
    return reader.last_export_error;
}

test "PeriodicMetricReader: shutdown brings forward the end of a running export" {
    if (@import("build_options").otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var exporter: SlowExporter = .{ .times_out = true };
    try std.testing.expectEqual(@as(?anyerror, error.Timeout), try shutdownDuringExport(&exporter, 100));
    // The collector does not answer, so there is no second try.
    try std.testing.expectEqual(1, exporter.calls);
}

test "PeriodicMetricReader: the last export does not pay for the one before" {
    if (@import("build_options").otel_disabled or builtin.single_threaded) return error.SkipZigTest;
    var exporter: SlowExporter = .{ .times_out = false };
    try std.testing.expectEqual(null, try shutdownDuringExport(&exporter, null));
    try std.testing.expectEqual(2, exporter.calls);
    try std.testing.expect(exporter.left_after_first_ns > 0);
    try std.testing.expect(exporter.left_at_last_ns > exporter.left_after_first_ns);
}
