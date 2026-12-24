// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// Exporter contracts and processor primitives shared across signals.
//
// Each signal (traces, metrics, logs, profiles) has its own typed exporter
// that wraps a vtable. Processors own buffering, retries, and worker
// lifecycles; exporters only encode and ship a single batch.

const std = @import("std");
const time_limit = @import("../internal/time_limit.zig");
const trace_api = @import("../api/trace.zig");
const metrics_api = @import("../api/metrics.zig");
const logs_api = @import("../api/logs.zig");
const attrs_mod = @import("../internal/attributes.zig");
const Resource = @import("resource.zig").Resource;
const build_options = @import("build_options");

// Comptime-conditional thread-pool import. Mirrors the slog/metrics
// pattern: when the build flag is off the alias is an empty struct so
// every reference in this file is gated behind the same `if` check and
// dead-code-eliminated.
const tp = if (build_options.use_devnw_pool) @import("thread_pool") else struct {};
const internal_sync = @import("../internal/sync.zig");

const log = std.log.scoped(.otel);

// ---------------------------------------------------------------- Span export

pub const SpanData = struct {
    name: []const u8,
    span_context: @import("../api/context.zig").SpanContext,
    parent_span_id: @import("../internal/id.zig").SpanId = .invalid,
    kind: trace_api.SpanKind = .internal,
    start_unix_nano: u64,
    end_unix_nano: u64,
    status_code: trace_api.StatusCode = .unset,
    status_description: []const u8 = "",
    attributes: *const attrs_mod.AttributeSet,
    events: []const trace_api.Event,
    links: []const trace_api.Link,
    instrumentation_scope: trace_api.InstrumentationScope,
    resource: *const Resource,
    dropped_attributes_count: u32 = 0,
    dropped_events_count: u32 = 0,
    dropped_links_count: u32 = 0,
};

pub const SpanExportResult = enum { success, partial_success, failure };

pub const SpanExporter = struct {
    ctx: ?*anyopaque,
    exportFn: *const fn (?*anyopaque, []const SpanData) anyerror!SpanExportResult,
    shutdownFn: *const fn (?*anyopaque) void,
    forceFlushFn: *const fn (?*anyopaque, u64) anyerror!void,

    pub fn exportSpans(self: SpanExporter, items: []const SpanData) !SpanExportResult {
        return try self.exportFn(self.ctx, items);
    }

    pub fn shutdown(self: SpanExporter) void {
        self.shutdownFn(self.ctx);
    }

    pub fn forceFlush(self: SpanExporter, timeout_ms: u64) !void {
        try self.forceFlushFn(self.ctx, timeout_ms);
    }
};

pub const SpanProcessor = struct {
    ctx: ?*anyopaque,
    onEndFn: *const fn (?*anyopaque, *trace_api.SpanState) void,
    forceFlushFn: *const fn (?*anyopaque, u64) anyerror!void,
    shutdownFn: *const fn (?*anyopaque) void,

    pub fn onEnd(self: SpanProcessor, span: *trace_api.SpanState) void {
        self.onEndFn(self.ctx, span);
    }

    pub fn forceFlush(self: SpanProcessor, timeout_ms: u64) !void {
        try self.forceFlushFn(self.ctx, timeout_ms);
    }

    pub fn shutdown(self: SpanProcessor) void {
        self.shutdownFn(self.ctx);
    }
};

/// Spans or log records that a processor without a queue could not export.
/// Whoever ended the span or logged the record is not told, and there is no
/// log line for each, because a log bridge would turn it into another record.
pub const ExportFailures = struct {
    /// Guards the other fields.
    mutex: internal_sync.Mutex = .{},
    count: u64 = 0,
    latest: anyerror = error.ExportFailed,
    /// `count` as of the last `forceFlush`.
    returned: u64 = 0,
    warned: bool = false,

    /// Take the result of exporting one item.
    pub fn check(self: *ExportFailures, result: anyerror!SpanExportResult) void {
        const err: anyerror = if (result) |value| switch (value) {
            .success, .partial_success => return,
            .failure => error.ExportFailed,
        } else |err| err;
        self.mutex.lock();
        defer self.mutex.unlock();
        self.count += 1;
        self.latest = err;
    }

    /// Return the latest error, unless an earlier call did.
    pub fn flush(self: *ExportFailures) anyerror!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.count == self.returned) return;
        self.returned = self.count;
        return self.latest;
    }

    /// Log the number of lost items, only once.
    pub fn warn(self: *ExportFailures, comptime items: []const u8) void {
        self.mutex.lock();
        const count = if (self.warned) 0 else self.count;
        self.warned = self.warned or count > 0;
        const latest = self.latest;
        self.mutex.unlock();
        if (count > 0) log.warn(items ++ " not exported: {d}, the last because of {t}", .{ count, latest });
    }
};

/// Synchronous span processor — calls the exporter inline on `onEnd`.
/// Suitable for tests, the in-memory exporter, and short-lived CLIs.
pub const SimpleSpanProcessor = struct {
    allocator: std.mem.Allocator,
    exporter: SpanExporter,
    resource_ref: *const Resource,
    failures: ExportFailures = .{},

    pub fn init(allocator: std.mem.Allocator, exporter: SpanExporter, resource_ref: *const Resource) SimpleSpanProcessor {
        return .{ .allocator = allocator, .exporter = exporter, .resource_ref = resource_ref };
    }

    pub fn processor(self: *SimpleSpanProcessor) SpanProcessor {
        return .{ .ctx = self, .onEndFn = simpleOnEnd, .forceFlushFn = simpleForceFlush, .shutdownFn = simpleShutdown };
    }
};

fn simpleOnEnd(ctx: ?*anyopaque, span: *trace_api.SpanState) void {
    const self: *SimpleSpanProcessor = @ptrCast(@alignCast(ctx.?));
    defer span.recycle();
    const data: SpanData = .{
        .name = span.name,
        .span_context = span.sc,
        .parent_span_id = span.parent_span_id,
        .kind = span.kind,
        .start_unix_nano = span.start_unix_nano,
        .end_unix_nano = span.end_unix_nano orelse span.start_unix_nano,
        .status_code = span.status_code,
        .status_description = span.status_description,
        .attributes = &span.attributes,
        .events = span.events.items,
        .links = span.links.items,
        .instrumentation_scope = span.instrumentation_scope,
        .resource = self.resource_ref,
        .dropped_attributes_count = span.attributes.dropped,
    };
    self.failures.check(self.exporter.exportSpans(&[_]SpanData{data}));
}

fn simpleForceFlush(ctx: ?*anyopaque, timeout_ms: u64) anyerror!void {
    const self: *SimpleSpanProcessor = @ptrCast(@alignCast(ctx.?));
    const flushed = self.exporter.forceFlush(timeout_ms);
    try self.failures.flush();
    return flushed;
}

fn simpleShutdown(ctx: ?*anyopaque) void {
    const self: *SimpleSpanProcessor = @ptrCast(@alignCast(ctx.?));
    self.failures.warn("spans");
    self.exporter.shutdown();
}

/// Batched span processor — buffers spans and dispatches them on
/// `forceFlush` or when the queue reaches `max_export_batch_size`. The
/// 0.16 stdlib moved background coordination behind the `std.Io`
/// interface; until callers wire an `Io` instance through, the processor
/// runs synchronously on the producer thread. Spec ordering and
/// drop-count semantics are preserved.
pub const BatchSpanProcessorOptions = struct {
    max_queue_size: usize = 2048,
    max_export_batch_size: usize = 512,
    schedule_delay_ms: u64 = 5_000,
    /// Maximum time (ms) to wait for any single export call before
    /// returning `error.ExportTimeout`. Mirrors the spec's
    /// `OTEL_BSP_EXPORT_TIMEOUT` knob and the runtime `forceFlush`
    /// timeout used by callers. Default 30_000ms per the spec.
    /// GAP-ENV-BSP (#33).
    export_timeout_ms: u64 = 30_000,
    /// 0 keeps the synchronous drain. >0 spawns a DevNW thread-pool with
    /// the given worker count when `-Dotel_use_devnw_pool=true`. The
    /// option is silently ignored (synchronous drain stays in effect)
    /// when the build flag is off so callers can set it unconditionally.
    async_workers: u32 = 0,
};

/// Optional thread-pool handle. Only present when
/// `build_options.use_devnw_pool == true` and `options.async_workers > 0`.
/// The conditional type keeps the `?*tp.ThreadPool` field absent (well,
/// `?*void`-sized) in builds compiled with the flag off so the
/// synchronous-drain hot path is untouched.
const PoolHandle = if (build_options.use_devnw_pool) ?*tp.ThreadPool else ?*void;

/// Queue mutex. Real on both build paths because `onEnd` can be called
/// concurrently from many producer threads (e.g. a shard-worker pool
/// fanning span emission across cores) regardless of whether the BSP
/// drains synchronously or via the DevNW thread-pool. The previous
/// no-op fallback assumed a single producer thread and let
/// `std.ArrayList(...).append` race on the synchronous-drain path,
/// corrupting `queue.items` and tearing the `@memcpy(out, items[0..n])`
/// inside `drainLocked`. The thread-pool's `sync.Mutex` wraps
/// `std.Io.Mutex` with the legacy zero-arg API so we don't have to
/// plumb an `io` through the processor surface; the no-pool path uses
/// `internal/sync.zig`'s `Mutex` (a thin local wrapper around
/// `std.Io.Mutex.lockUncancelable`) to keep the same zero-arg shape
/// without taking on the thread-pool import.
const QueueMutex = if (build_options.use_devnw_pool) tp.sync.Mutex else internal_sync.Mutex;

/// Flush-completion condition variable. `batchForceFlush` waits on it
/// instead of busy-polling; workers broadcast when they decrement
/// `pending_tasks`. Reduces wake-up latency from the legacy 200µs poll
/// floor (F-3) to whatever the OS futex round-trip costs (low µs on
/// Linux). Compiles to an empty stub when the async pool is off, since
/// the synchronous-drain path doesn't need to wait on workers.
const FlushCond = if (build_options.use_devnw_pool) tp.sync.Condition else struct {};

pub const BatchSpanProcessor = struct {
    allocator: std.mem.Allocator,
    exporter: SpanExporter,
    resource_ref: *const Resource,
    options: BatchSpanProcessorOptions,
    queue: std.ArrayList(*trace_api.SpanState),
    /// Guards `queue` and the state below that names it. Never held while
    /// exporting.
    mutex: QueueMutex = .{},
    /// Serializes exporter invocations across drain tasks. Many
    /// downstream `SpanExporter` impls (the in-memory recorder, the
    /// stdout JSON writer, the OTLP/HTTP path) are not thread-safe, and
    /// the spec only requires that batch ordering be preserved per
    /// export call — concurrent exports would also break per-attempt
    /// retry accounting. The mutex is uncontended in single-worker
    /// configurations and only guards the cross-thread fan-out case.
    export_mutex: QueueMutex = .{},
    /// Tasks submitted to the pool that have not ended. `forceFlush` waits
    /// on `flush_cond` until both this and the queue are empty. Guarded by
    /// `mutex`.
    pending_tasks: u32 = 0,
    /// Broadcast by every worker as it decrements `pending_tasks`.
    /// Replaces the F-3 busy-poll: `batchForceFlush` waits on this
    /// against the remaining timeout budget instead of sleeping
    /// 200µs and re-checking.
    flush_cond: FlushCond = .{},
    /// Spans that were not exported: the queue was full, their export failed,
    /// or shutdown did not get to them. Guarded by `mutex`.
    dropped: u32 = 0,
    /// Threads of others that are in `onEnd` or `forceFlush`, from their first
    /// access to the processor to their last. `deinit` waits for them.
    visitors: std.atomic.Value(u32) = .init(0),
    /// Those of them that shutdown has to wait for, because they may export:
    /// their span was accepted, or they flush. None is added once `stopping`
    /// is set, so the wait ends however many spans still end. Guarded by
    /// `mutex`.
    exporting: u32 = 0,
    /// Set when shutdown begins: spans that end from now on are dropped.
    /// Guarded by `mutex`.
    stopping: bool = false,
    /// The last export timed out. After shutdown began, the remaining spans
    /// are then dropped instead of waiting for the collector again. Guarded
    /// by `mutex`.
    timed_out: bool = false,
    /// `forceFlush` compares this to learn of failures on other threads, and
    /// returns the latest error. Both guarded by `mutex`.
    failed_exports: u64 = 0,
    last_export_error: anyerror = error.ExportFailed,
    /// The limit of every export, on whichever thread. Shutdown sets it.
    deadline: time_limit.Deadline = .{},
    /// Active iff `build_options.use_devnw_pool` *and*
    /// `options.async_workers > 0`. Owned and torn down by `deinit`.
    pool: PoolHandle = null,
    /// Periodic-drain timer thread. Spawned in `init` when
    /// `use_devnw_pool && async_workers > 0 && schedule_delay_ms > 0`;
    /// joined in `deinit`. See ADR-0002.
    timer_thread: ?std.Thread = null,
    /// Latched true by shutdown to signal the timer thread to exit.
    shutdown_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Pair used to interrupt the timer's `timedWait` on shutdown so
    /// `deinit` doesn't wait for the next tick.
    shutdown_mu: QueueMutex = .{},
    shutdown_cond: FlushCond = .{},

    pub fn init(allocator: std.mem.Allocator, exporter: SpanExporter, resource_ref: *const Resource, options: BatchSpanProcessorOptions) !*BatchSpanProcessor {
        const self = try allocator.create(BatchSpanProcessor);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .exporter = exporter,
            .resource_ref = resource_ref,
            .options = options,
            .queue = .empty,
        };
        if (build_options.use_devnw_pool) {
            if (options.async_workers > 0) {
                const pool = try allocator.create(tp.ThreadPool);
                errdefer allocator.destroy(pool);
                // Configure a small pool sized to the caller's
                // `async_workers`. `default_backpressure = .block` makes
                // `submit()` wait on a full queue rather than dropping
                // spans on the producer side; the bounded-queue contract
                // (`max_queue_size`) is still enforced before we enqueue
                // a drain task, so the producer never blocks past one
                // task scheduling latency under steady-state load.
                pool.* = try tp.ThreadPool.init(allocator, .{
                    .max_threads = options.async_workers,
                    .min_threads = options.async_workers,
                    .queue_capacity = 1024,
                    .default_backpressure = .block,
                });
                self.pool = pool;

                // Start the periodic-drain timer (ADR-0002). Bound by
                // `schedule_delay_ms`; opt out by setting that to 0.
                if (options.schedule_delay_ms > 0) {
                    self.timer_thread = std.Thread.spawn(.{}, timerLoop, .{self}) catch null;
                }
            }
        }
        return self;
    }

    fn timerLoop(self: *BatchSpanProcessor) void {
        if (!build_options.use_devnw_pool) return;
        const scope = time_limit.follow(&self.deadline);
        defer scope.end();
        const delay_ns: u64 = self.options.schedule_delay_ms * std.time.ns_per_ms;
        while (!self.shutdown_requested.load(.acquire)) {
            self.shutdown_mu.lock();
            // Again under the mutex, or the wake-up could come in between.
            if (self.shutdown_requested.load(.acquire)) return self.shutdown_mu.unlock();
            // timedWait may return early via spurious wakeup or a
            // shutdown broadcast. The shutdown flag check on every
            // outer-loop iteration handles both.
            self.shutdown_cond.timedWait(&self.shutdown_mu, delay_ns) catch {};
            self.shutdown_mu.unlock();

            if (self.shutdown_requested.load(.acquire)) return;

            // If the queue has anything in it, kick a drain. The
            // queue-fill trigger in `batchOnEnd` is unchanged; this
            // timer only catches under-batch-size queues that would
            // otherwise sit until the next forceFlush.
            self.mutex.lock();
            const has_items = self.queue.items.len > 0;
            self.mutex.unlock();
            if (has_items) async_pool.submitDrain(self);
        }
    }

    /// Call `shutdown` before, or what is still queued is dropped. A processor
    /// of a `TracerProvider` has to outlive it.
    ///
    /// Waits for every thread that is in the processor. One that enters only
    /// afterwards cannot be noticed: the caller has to make sure that no more
    /// spans end. Like shutdown, it must not be called by an exporter, and
    /// takes as long as one that ignores the time limit.
    pub fn deinit(self: *BatchSpanProcessor) void {
        _ = self.beginShutdown();
        self.endExports();
        // Also for the threads whose span was dropped.
        while (self.visitors.load(.acquire) > 0) pause();
        if (build_options.use_devnw_pool) {
            if (self.pool) |pool| {
                pool.deinit();
                self.allocator.destroy(pool);
                self.pool = null;
            }
        }
        self.queue.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Accept no more spans, and bring forward the end of running exports.
    /// False if this happened before.
    fn beginShutdown(self: *BatchSpanProcessor) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopping) return false;
        self.stopping = true;
        // What happened earlier says nothing about the collector now.
        self.timed_out = false;
        self.deadline.shorten(time_limit.earliest(time_limit.current(), time_limit.after(time_limit.shutdown_timeout_ms)));
        return true;
    }

    /// End the timer and the workers, wait for the other threads that may
    /// export and drop what is left. Afterwards no thread uses the exporter or
    /// a span that the processor accepted.
    ///
    /// The threads finish soon after `deadline`, unless an exporter ignores
    /// the time limit. The wait then goes on for as long as that takes.
    /// Giving up would not be safe even if the processor were never freed,
    /// because the caller frees the exporter, and the provider the spans.
    fn endExports(self: *BatchSpanProcessor) void {
        self.stopWorkers();
        self.mutex.lock();
        defer self.mutex.unlock();
        while (self.exporting > 0) {
            self.mutex.unlock();
            defer self.mutex.lock();
            pause();
        }
        self.dropQueued();
    }

    fn pause() void {
        std.Io.sleep(internal_sync.io(), .fromMilliseconds(1), .awake) catch {};
    }

    fn exportingEnded(self: *BatchSpanProcessor) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.exporting -= 1;
    }

    fn enter(self: *BatchSpanProcessor) void {
        _ = self.visitors.fetchAdd(1, .acquire);
    }

    /// Nothing of the processor may be used after this, not even a mutex.
    fn leave(self: *BatchSpanProcessor) void {
        _ = self.visitors.fetchSub(1, .release);
    }

    /// The pool itself stays until `deinit`, because threads that end spans
    /// may still try to submit to it.
    fn stopWorkers(self: *BatchSpanProcessor) void {
        if (!build_options.use_devnw_pool) return;
        // The timer first, because it submits to the pool.
        if (self.timer_thread) |t| {
            self.shutdown_requested.store(true, .release);
            self.shutdown_mu.lock();
            self.shutdown_cond.broadcast();
            self.shutdown_mu.unlock();
            t.join();
            self.timer_thread = null;
        }
        // Runs what was submitted. Without a timeout this cannot fail.
        if (self.pool) |pool| pool.shutdown(.drain, null) catch unreachable;
    }

    /// Caller must hold `mutex`.
    fn dropQueued(self: *BatchSpanProcessor) void {
        for (self.queue.items) |s| s.recycle();
        self.dropped +|= @intCast(self.queue.items.len);
        self.queue.clearRetainingCapacity();
    }

    pub fn processor(self: *BatchSpanProcessor) SpanProcessor {
        return .{ .ctx = self, .onEndFn = batchOnEnd, .forceFlushFn = batchForceFlush, .shutdownFn = batchShutdown };
    }

    /// Pop up to `max_export_batch_size` spans from the queue. Caller
    /// must hold `self.mutex`.
    fn drainLocked(self: *BatchSpanProcessor) ![]*trace_api.SpanState {
        const n = @min(self.queue.items.len, self.options.max_export_batch_size);
        if (n == 0) return &[_]*trace_api.SpanState{};
        const out = try self.allocator.alloc(*trace_api.SpanState, n);
        @memcpy(out, self.queue.items[0..n]);
        const rem = self.queue.items.len - n;
        std.mem.copyForwards(*trace_api.SpanState, self.queue.items[0..rem], self.queue.items[n..]);
        self.queue.shrinkRetainingCapacity(rem);
        return out;
    }

    /// Export one batch on the calling thread.
    fn exportNext(self: *BatchSpanProcessor) void {
        const scope = time_limit.follow(&self.deadline);
        defer scope.end();
        // Serialize the exporter call so two threads can't simultaneously
        // use a non-thread-safe `SpanExporter` (the in-memory recorder,
        // OTLP/HTTP, etc.).
        if (!self.lockExporter()) return;
        defer self.export_mutex.unlock();
        _ = self.exportNextLocked();
    }

    /// Take a batch from the queue and export it. False if there was none.
    /// Caller must hold `export_mutex`, but not `mutex`.
    fn exportNextLocked(self: *BatchSpanProcessor) bool {
        const batch = self.takeBatch() orelse return false;
        defer self.release(batch);
        if (self.givesUp()) {
            self.recordFailure(error.Timeout, batch.len);
        } else if (self.send(batch)) {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.timed_out = false;
        } else |err| self.recordFailure(err, batch.len);
        return true;
    }

    fn takeBatch(self: *BatchSpanProcessor) ?[]*trace_api.SpanState {
        self.mutex.lock();
        defer self.mutex.unlock();
        const batch = self.drainLocked() catch return null;
        return if (batch.len == 0) null else batch;
    }

    /// Give the spans of `batch` back to their provider.
    fn release(self: *BatchSpanProcessor, batch: []*trace_api.SpanState) void {
        for (batch) |s| s.recycle();
        self.allocator.free(batch);
    }

    fn givesUp(self: *BatchSpanProcessor) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.stopping and self.timed_out;
    }

    fn recordFailure(self: *BatchSpanProcessor, err: anyerror, count: usize) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.timed_out = err == error.Timeout;
        self.failed_exports += 1;
        self.last_export_error = if (self.timed_out) error.ExportTimeout else err;
        self.dropped +|= @intCast(count);
    }

    fn send(self: *BatchSpanProcessor, batch: []*trace_api.SpanState) !void {
        const datas = try self.allocator.alloc(SpanData, batch.len);
        defer self.allocator.free(datas);
        for (batch, datas) |span, *data| {
            data.* = .{
                .name = span.name,
                .span_context = span.sc,
                .parent_span_id = span.parent_span_id,
                .kind = span.kind,
                .start_unix_nano = span.start_unix_nano,
                .end_unix_nano = span.end_unix_nano orelse span.start_unix_nano,
                .status_code = span.status_code,
                .status_description = span.status_description,
                .attributes = &span.attributes,
                .events = span.events.items,
                .links = span.links.items,
                .instrumentation_scope = span.instrumentation_scope,
                .resource = self.resource_ref,
                .dropped_attributes_count = span.attributes.dropped,
            };
        }
        const result = try self.exporter.exportSpans(datas);
        if (result == .failure) return error.ExportFailed;
    }

    /// Lock `export_mutex`. False when another thread's export lasts longer
    /// than the time limit of this one.
    fn lockExporter(self: *BatchSpanProcessor) bool {
        if (time_limit.current() == .none) {
            self.export_mutex.lock();
            return true;
        }
        while (!self.export_mutex.tryLock()) {
            if (!time_limit.sleep(std.time.ns_per_ms)) return false;
        }
        return true;
    }
};

/// Async-path helpers, lazily compiled. Referenced exclusively from
/// inside `if (build_options.use_devnw_pool)` blocks below; with the
/// flag off the namespace is empty and the symbols are never analyzed
/// (Zig 0.16's lazy evaluation of comptime-conditional branches keeps
/// the typed pool API out of the no-pool build graph).
const async_pool = if (build_options.use_devnw_pool) struct {
    /// Count a task as ended and wake the threads in `batchForceFlush`.
    fn drainCompleted(self: *BatchSpanProcessor) void {
        // Under the mutex, or a waiter that has just checked the counter and
        // is about to sleep would miss the wake-up.
        self.mutex.lock();
        self.pending_tasks -= 1;
        self.mutex.unlock();
        self.flush_cond.broadcast();
    }

    fn drainTask(ctx: *anyopaque, _: *tp.TaskContext) void {
        const self: *BatchSpanProcessor = @ptrCast(@alignCast(ctx));
        defer drainCompleted(self);
        self.exportNext();
    }

    /// Submit a task for each batch in the queue, and sleep until all have
    /// ended or `error.ExportTimeout` is due.
    fn drainQueue(self: *BatchSpanProcessor, failures_before: u64) error{ExportTimeout}!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        while (true) {
            if (timedOutSince(self, failures_before)) return error.ExportTimeout;
            const queued = self.queue.items.len;
            if (queued == 0 and self.pending_tasks == 0) return;
            const limit = time_limit.current();
            if (time_limit.hasPassed(limit)) return error.ExportTimeout;

            // One task per batch. More would fill the pool's queue while
            // the exporter waits, and then block this thread.
            if (queued > self.pending_tasks * self.options.max_export_batch_size) {
                self.mutex.unlock();
                defer self.mutex.lock();
                submitDrain(self);
                continue;
            }
            self.flush_cond.timedWait(&self.mutex, time_limit.remainingNs(time_limit.nextCheck(limit))) catch {};
        }
    }

    /// Submit a drain task. `drainCompleted` follows in any case.
    fn submitDrain(self: *BatchSpanProcessor) void {
        const pool = self.pool orelse return;
        self.mutex.lock();
        self.pending_tasks += 1;
        self.mutex.unlock();
        _ = pool.submit(drainTask, @ptrCast(self), .{}) catch {
            // Inline-drain fallback so the bounded queue can't grow
            // unbounded if the pool's queue is full, the descriptor
            // pool is exhausted, or the pool is shut down.
            defer drainCompleted(self);
            self.exportNext();
        };
    }
} else struct {};

fn batchOnEnd(ctx: ?*anyopaque, span: *trace_api.SpanState) void {
    const self: *BatchSpanProcessor = @ptrCast(@alignCast(ctx.?));
    self.enter();
    defer self.leave();
    const should_flush = enqueue(self, span) orelse return span.recycle();
    defer self.exportingEnded();
    if (!should_flush) return;

    if (build_options.use_devnw_pool) {
        if (self.pool != null) {
            async_pool.submitDrain(self);
            return;
        }
    }
    self.exportNext();
}

/// Whether the queue now holds a batch, or null if the span is dropped.
/// Otherwise `exportingEnded` has to follow.
fn enqueue(self: *BatchSpanProcessor, span: *trace_api.SpanState) ?bool {
    self.mutex.lock();
    defer self.mutex.unlock();
    if (!self.stopping and self.queue.items.len < self.options.max_queue_size) {
        if (self.queue.append(self.allocator, span)) {
            self.exporting += 1;
            return self.queue.items.len >= self.options.max_export_batch_size;
        } else |_| {}
    }
    self.dropped +|= 1;
    return null;
}

/// Export what is queued. When the collector does not answer or the time is
/// up, the spans that were not tried stay queued. Any other failure drops its
/// batch, and is returned after the remaining ones were exported.
///
/// Once shutdown has begun, which exports the queue itself, this does nothing.
/// It returns `error.ShutdownInProgress` as long as there is something left.
fn batchForceFlush(ctx: ?*anyopaque, timeout_ms: u64) anyerror!void {
    const self: *BatchSpanProcessor = @ptrCast(@alignCast(ctx.?));
    self.enter();
    defer self.leave();
    {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.stopping) {
            if (self.queue.items.len > 0 or self.exporting > 0) return error.ShutdownInProgress;
            return;
        }
        self.exporting += 1;
    }
    defer self.exportingEnded();
    return flush(self, timeout_ms);
}

fn flush(self: *BatchSpanProcessor, timeout_ms: u64) anyerror!void {
    const outer = time_limit.start(timeout_ms);
    defer outer.end();
    const scope = time_limit.follow(&self.deadline);
    defer scope.end();

    self.mutex.lock();
    const failures_before = self.failed_exports;
    self.mutex.unlock();
    try exportQueue(self, failures_before);
    const flushed = self.exporter.forceFlush(time_limit.remainingMs(time_limit.current()));
    self.mutex.lock();
    defer self.mutex.unlock();
    if (self.failed_exports != failures_before) return self.last_export_error;
    return flushed;
}

/// Caller must hold `mutex`.
fn timedOutSince(self: *BatchSpanProcessor, failures_before: u64) bool {
    return self.failed_exports != failures_before and self.timed_out;
}

fn exportQueue(self: *BatchSpanProcessor, failures_before: u64) error{ExportTimeout}!void {
    if (build_options.use_devnw_pool) {
        if (self.pool != null) return async_pool.drainQueue(self, failures_before);
    }
    // Also waits for an export that is running on another thread.
    if (!self.lockExporter()) return error.ExportTimeout;
    defer self.export_mutex.unlock();
    while (true) {
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (timedOutSince(self, failures_before)) return error.ExportTimeout;
            if (self.queue.items.len == 0) return;
        }
        if (time_limit.hasPassed(time_limit.current())) return error.ExportTimeout;
        // Without memory for a batch, the queue does not shrink.
        if (!self.exportNextLocked()) return error.ExportTimeout;
    }
}

fn batchShutdown(ctx: ?*anyopaque) void {
    const self: *BatchSpanProcessor = @ptrCast(@alignCast(ctx.?));
    if (!self.beginShutdown()) return;
    self.mutex.lock();
    const dropped_before = self.dropped;
    self.mutex.unlock();
    // What cannot be exported any more is counted below.
    flush(self, time_limit.shutdown_timeout_ms) catch {};
    self.endExports();
    self.mutex.lock();
    const dropped = self.dropped - dropped_before;
    self.mutex.unlock();
    if (dropped > 0) log.warn("spans not exported before shutdown: {d}", .{dropped});
    self.exporter.shutdown();
}

// ---------------------------------------------------------------- Metric export

pub const NumberValue = union(enum) {
    int: i64,
    double: f64,
};

pub const HistogramPoint = struct {
    bounds: []const f64,
    counts: []const u64,
    sum: f64,
    count: u64,
    min: ?f64,
    max: ?f64,
};

pub const DataPoint = struct {
    attributes: ?*const attrs_mod.AttributeSet = null,
    start_unix_nano: u64,
    time_unix_nano: u64,
    value: union(enum) {
        number: NumberValue,
        histogram: HistogramPoint,
    },
};

pub const MetricData = struct {
    name: []const u8,
    description: []const u8,
    unit: []const u8,
    kind: metrics_api.InstrumentKind,
    temporality: metrics_api.Temporality,
    is_monotonic: bool = true,
    points: []const DataPoint,
    instrumentation_scope: trace_api.InstrumentationScope,
    resource: *const Resource,
};

pub const MetricExporter = struct {
    ctx: ?*anyopaque,
    exportFn: *const fn (?*anyopaque, []const MetricData) anyerror!SpanExportResult,
    shutdownFn: *const fn (?*anyopaque) void,
    forceFlushFn: *const fn (?*anyopaque, u64) anyerror!void,

    pub fn exportMetrics(self: MetricExporter, items: []const MetricData) !SpanExportResult {
        return try self.exportFn(self.ctx, items);
    }

    pub fn shutdown(self: MetricExporter) void {
        self.shutdownFn(self.ctx);
    }

    pub fn forceFlush(self: MetricExporter, timeout_ms: u64) !void {
        try self.forceFlushFn(self.ctx, timeout_ms);
    }
};

// ---------------------------------------------------------------- Log export

pub const LogData = struct {
    record: logs_api.LogRecord,
    instrumentation_scope: trace_api.InstrumentationScope,
    resource: *const Resource,
};

pub const LogExporter = struct {
    ctx: ?*anyopaque,
    exportFn: *const fn (?*anyopaque, []const LogData) anyerror!SpanExportResult,
    shutdownFn: *const fn (?*anyopaque) void,
    forceFlushFn: *const fn (?*anyopaque, u64) anyerror!void,

    pub fn exportLogs(self: LogExporter, items: []const LogData) !SpanExportResult {
        return try self.exportFn(self.ctx, items);
    }

    pub fn shutdown(self: LogExporter) void {
        self.shutdownFn(self.ctx);
    }

    pub fn forceFlush(self: LogExporter, timeout_ms: u64) !void {
        try self.forceFlushFn(self.ctx, timeout_ms);
    }
};

pub const LogProcessor = struct {
    ctx: ?*anyopaque,
    onEmitFn: *const fn (?*anyopaque, logs_api.LogRecord) void,
    forceFlushFn: *const fn (?*anyopaque, u64) anyerror!void,
    shutdownFn: *const fn (?*anyopaque) void,

    pub fn onEmit(self: LogProcessor, record: logs_api.LogRecord) void {
        self.onEmitFn(self.ctx, record);
    }

    pub fn forceFlush(self: LogProcessor, timeout_ms: u64) !void {
        try self.forceFlushFn(self.ctx, timeout_ms);
    }

    pub fn shutdown(self: LogProcessor) void {
        self.shutdownFn(self.ctx);
    }
};

// ---------------------------------------------------------------- Retry helper

pub const RetryPolicy = struct {
    initial_backoff_ms: u64 = 100,
    multiplier: u64 = 2,
    max_backoff_ms: u64 = 5_000,
    max_elapsed_ms: u64 = 30_000,
    seed: u64 = 0xC0FFEE,
};

/// Returns the next backoff delay in nanoseconds, applying full jitter.
/// `attempt` starts at 0. `prng` points to anything with a `random()` method,
/// such as `std.Random.DefaultPrng` or the thread-safe generator in `id.zig`.
// fips-exempt: non-security — full-jitter retry backoff randomness; not a secret.
pub fn nextBackoff(policy: RetryPolicy, attempt: u32, prng: anytype) u64 {
    var delay_ms = policy.initial_backoff_ms;
    var i: u32 = 0;
    while (i < attempt) : (i += 1) {
        const next = std.math.mul(u64, delay_ms, policy.multiplier) catch policy.max_backoff_ms;
        delay_ms = if (next > policy.max_backoff_ms) policy.max_backoff_ms else next;
    }
    const jittered = prng.random().uintAtMost(u64, delay_ms);
    return jittered * std.time.ns_per_ms;
}

/// State carried across iterations of an exporter retry loop. Keeps the
/// per-attempt accounting and the actual sleep in one place so HTTP and
/// gRPC exporters share the bounded-retry contract instead of each
/// reimplementing it (and forgetting to sleep, which was P-N1 / P-N2).
pub const RetryState = struct {
    attempt: u32 = 0,
    elapsed_ms: u64 = 0,
    policy: RetryPolicy = .{},
    max_attempts: u32 = 5,
    /// Whether `shouldRetry` gave up only because the time limit of the
    /// calling thread was too close.
    out_of_time: bool = false,

    /// Increment the attempt counter, compute backoff, and sleep the
    /// calling thread for that backoff. Returns `true` when the caller
    /// should continue the retry loop, `false` when the budget is
    /// exhausted (in which case the caller should return the error of
    /// `failure`). Does not sleep on the exhaustion path, nor
    /// when the backoff would use up the time limit of the calling thread.
    // fips-exempt: non-security — retry-backoff jitter (see nextBackoff).
    pub fn shouldRetry(self: *RetryState, prng: anytype) bool {
        self.attempt += 1;
        const backoff_ns = nextBackoff(self.policy, self.attempt, prng);
        self.elapsed_ms += backoff_ns / std.time.ns_per_ms;
        if (self.attempt >= self.max_attempts or self.elapsed_ms >= self.policy.max_elapsed_ms) return false;
        self.out_of_time = backoff_ns >= time_limit.remainingNs(time_limit.current()) or !time_limit.sleep(backoff_ns);
        return !self.out_of_time;
    }

    /// Why `shouldRetry` returned false.
    pub fn failure(self: RetryState) error{ Timeout, RetryExhausted } {
        return if (self.out_of_time) error.Timeout else error.RetryExhausted;
    }
};

test "retry backoff scales with attempt" {
    // fips-exempt: non-security — deterministic test PRNG.
    var prng = std.Random.DefaultPrng.init(1);
    const p = RetryPolicy{};
    const a = nextBackoff(p, 0, &prng);
    const b = nextBackoff(p, 4, &prng);
    try std.testing.expect(b >= a or a == 0);
}

test "retry state honors max_attempts" {
    // fips-exempt: non-security — deterministic test PRNG.
    var prng = std.Random.DefaultPrng.init(1);
    var st: RetryState = .{
        .max_attempts = 2,
        .policy = .{ .initial_backoff_ms = 0, .max_backoff_ms = 0, .max_elapsed_ms = 1_000_000 },
    };
    try std.testing.expect(st.shouldRetry(&prng));
    try std.testing.expect(!st.shouldRetry(&prng));
    try std.testing.expectEqual(@as(u32, 2), st.attempt);
    try std.testing.expectEqual(error.RetryExhausted, st.failure());
}

test "a retry is not waited for when the pause does not fit into the time left" {
    // fips-exempt: non-security — deterministic test PRNG.
    var prng = std.Random.DefaultPrng.init(1);
    const scope = time_limit.start(20_000);
    defer scope.end();
    var st: RetryState = .{ .policy = .{ .initial_backoff_ms = 20_000_000, .max_backoff_ms = 20_000_000, .max_elapsed_ms = std.math.maxInt(u64) } };
    try std.testing.expect(!st.shouldRetry(&prng));
    try std.testing.expectEqual(error.Timeout, st.failure());
    try std.testing.expect(!time_limit.hasPassed(time_limit.current()));
}

test "a pause between retries ends with the time limit" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var deadline: time_limit.Deadline = .{};
    const scope = time_limit.follow(&deadline);
    defer scope.end();
    const Shutdown = struct {
        fn run(shared: *time_limit.Deadline) void {
            _ = time_limit.sleep(50 * std.time.ns_per_ms);
            shared.shorten(time_limit.after(0));
        }
    };
    const thread = try std.Thread.spawn(.{}, Shutdown.run, .{&deadline});
    defer thread.join();
    // fips-exempt: non-security — deterministic test PRNG.
    var prng = std.Random.DefaultPrng.init(1);
    var st: RetryState = .{ .policy = .{ .initial_backoff_ms = 20_000_000, .max_backoff_ms = 20_000_000, .max_elapsed_ms = std.math.maxInt(u64) } };
    try std.testing.expect(!st.shouldRetry(&prng));
    try std.testing.expectEqual(error.Timeout, st.failure());
}

test "a task of the pool is counted as ended only under the mutex" {
    // Else `forceFlush` can miss it between its check and its sleep.
    if (!build_options.use_devnw_pool) return error.SkipZigTest;
    const Null = struct {
        fn exportSpans(_: ?*anyopaque, _: []const SpanData) anyerror!SpanExportResult {
            return .success;
        }
        fn shutdown(_: ?*anyopaque) void {}
        fn flush(_: ?*anyopaque, _: u64) anyerror!void {}
    };
    var resource = Resource.init(std.testing.allocator);
    defer resource.deinit();
    const exporter: SpanExporter = .{ .ctx = null, .exportFn = Null.exportSpans, .shutdownFn = Null.shutdown, .forceFlushFn = Null.flush };
    const bsp = try BatchSpanProcessor.init(std.testing.allocator, exporter, &resource, .{});
    defer bsp.deinit();

    bsp.pending_tasks = 1;
    bsp.mutex.lock();
    const thread = std.Thread.spawn(.{}, async_pool.drainCompleted, .{bsp}) catch |err| {
        bsp.mutex.unlock();
        return err;
    };
    _ = time_limit.sleep(50 * std.time.ns_per_ms);
    const counted = @atomicLoad(u32, &bsp.pending_tasks, .acquire) == 0;
    bsp.mutex.unlock();
    thread.join();
    try std.testing.expect(!counted);
    try std.testing.expectEqual(0, bsp.pending_tasks);
}
