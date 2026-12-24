// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// Trace SDK — TracerProvider, samplers, and Span lifecycle.

const std = @import("std");
const time_limit = @import("../internal/time_limit.zig");
const trace_api = @import("../api/trace.zig");
const ctx_mod = @import("../api/context.zig");
const id_mod = @import("../internal/id.zig");
const clock_mod = @import("../internal/clock.zig");
const attrs_mod = @import("../internal/attributes.zig");
const resource_mod = @import("resource.zig");
const Resource = resource_mod.Resource;
const exp = @import("export.zig");
const span_pool = @import("span_pool.zig");
const config_mod = @import("config.zig");
const exporter_factory = @import("exporter_factory.zig");

pub const SamplingDecision = enum {
    drop,
    record_only,
    record_and_sample,
};

pub const SamplingResult = struct {
    decision: SamplingDecision,
    /// Optional new tracestate to attach to the span context.
    trace_state: ?[]const u8 = null,
};

pub const Sampler = struct {
    ctx: ?*anyopaque = null,
    description: []const u8,
    sampleFn: *const fn (?*anyopaque, ctx_mod.Context, id_mod.TraceId, []const u8, trace_api.SpanKind) SamplingResult,

    pub fn shouldSample(self: Sampler, parent: ctx_mod.Context, trace_id: id_mod.TraceId, name: []const u8, kind: trace_api.SpanKind) SamplingResult {
        return self.sampleFn(self.ctx, parent, trace_id, name, kind);
    }
};

fn alwaysOnSample(_: ?*anyopaque, _: ctx_mod.Context, _: id_mod.TraceId, _: []const u8, _: trace_api.SpanKind) SamplingResult {
    return .{ .decision = .record_and_sample };
}

fn alwaysOffSample(_: ?*anyopaque, _: ctx_mod.Context, _: id_mod.TraceId, _: []const u8, _: trace_api.SpanKind) SamplingResult {
    return .{ .decision = .drop };
}

pub fn alwaysOn() Sampler {
    return .{ .description = "AlwaysOnSampler", .sampleFn = alwaysOnSample };
}

pub fn alwaysOff() Sampler {
    return .{ .description = "AlwaysOffSampler", .sampleFn = alwaysOffSample };
}

pub const ParentBased = struct {
    root_sampler: Sampler,

    pub fn init(root: Sampler) ParentBased {
        return .{ .root_sampler = root };
    }

    pub fn sampler(self: *const ParentBased) Sampler {
        return .{
            .ctx = @ptrCast(@constCast(self)),
            .description = "ParentBased",
            .sampleFn = parentBasedSample,
        };
    }
};

fn parentBasedSample(ctx: ?*anyopaque, parent: ctx_mod.Context, tid: id_mod.TraceId, name: []const u8, kind: trace_api.SpanKind) SamplingResult {
    const self: *const ParentBased = @ptrCast(@alignCast(ctx.?));
    if (parent.activeSpanContext()) |sc| {
        if (sc.flags.sampled) return .{ .decision = .record_and_sample };
        return .{ .decision = .drop };
    }
    return self.root_sampler.shouldSample(parent, tid, name, kind);
}

pub const TraceIdRatio = struct {
    threshold: u64,
    description_buf: [40]u8 = undefined,

    pub fn init(ratio: f64) TraceIdRatio {
        const clamped = std.math.clamp(ratio, 0.0, 1.0);
        const max: f64 = @floatFromInt(std.math.maxInt(u64));
        // maxInt(u64) rounds up to 2^64 as f64, so a ratio of 1.0 does not
        // fit in u64; lossyCast saturates.
        const t = std.math.lossyCast(u64, @floor(clamped * max));
        return .{ .threshold = t };
    }

    pub fn sampler(self: *TraceIdRatio) Sampler {
        const desc = std.fmt.bufPrint(self.description_buf[0..], "TraceIdRatioBased({d})", .{self.threshold}) catch self.description_buf[0..0];
        return .{
            .ctx = self,
            .description = desc,
            .sampleFn = ratioSample,
        };
    }
};

fn ratioSample(ctx: ?*anyopaque, _: ctx_mod.Context, tid: id_mod.TraceId, _: []const u8, _: trace_api.SpanKind) SamplingResult {
    const self: *TraceIdRatio = @ptrCast(@alignCast(ctx.?));
    // Use the low 8 bytes of the trace id as a u64.
    var lo: u64 = 0;
    for (tid.bytes[8..16], 0..) |b, i| {
        lo |= @as(u64, b) << @intCast(i * 8);
    }
    return if (lo < self.threshold) .{ .decision = .record_and_sample } else .{ .decision = .drop };
}

pub const TraceConfig = struct {
    resource: ?*Resource = null,
    sampler: ?Sampler = null,
    id_generator: ?id_mod.IdGenerator = null,
    clock: clock_mod.Clock = clock_mod.default,
    processors: []const exp.SpanProcessor = &.{},
    /// When `processors` is empty and a default exporter is supplied, the
    /// provider wraps it in a SimpleSpanProcessor.
    default_exporter: ?exp.SpanExporter = null,
    /// Options for the default BatchSpanProcessor that the provider
    /// constructs when `processors` is empty and `default_exporter` is
    /// supplied. Wires the `OTEL_BSP_*` env-var family through to BSP
    /// at construction time. `async_workers` defaults to 1 for the
    /// default provider path (preserving ADR-0003 behaviour) when this
    /// field is left at the spec defaults; callers building from a
    /// resolved `Config` should copy `Config.bsp` over and additionally
    /// set `async_workers` to the desired worker count.
    /// GAP-ENV-BSP (#33).
    bsp_options: exp.BatchSpanProcessorOptions = .{ .async_workers = 1 },
    max_attributes: usize = attrs_mod.max_attributes,
    /// Runtime kill-switch. When `true`, `tracer()` returns an API-layer
    /// noop tracer so every `startSpan` call collapses to `Span.noop`
    /// without touching the SDK pipeline. Mirrors the behaviour of the
    /// comptime `-Dotel_disabled=true` build flag, but at runtime so
    /// callers can wire it from `OTEL_SDK_DISABLED` (`Config.disabled`)
    /// or any other policy. The comptime flag still wins when set.
    disabled: bool = false,
};

/// The sampler a `Config` describes. `Sampler` handles point at the structs
/// behind them, so these live at a fixed heap address owned by the provider.
const ConfiguredSampler = struct {
    ratio: TraceIdRatio,
    parent: ParentBased,
    sampler: Sampler,

    fn create(allocator: std.mem.Allocator, kind: config_mod.SamplerKind, ratio: f64) !*ConfiguredSampler {
        const self = try allocator.create(ConfiguredSampler);
        self.ratio = TraceIdRatio.init(ratio);
        self.parent = ParentBased.init(switch (kind) {
            .parentbased_always_off => alwaysOff(),
            .parentbased_traceidratio => self.ratio.sampler(),
            else => alwaysOn(),
        });
        self.sampler = switch (kind) {
            .always_on => alwaysOn(),
            .always_off => alwaysOff(),
            .traceidratio => self.ratio.sampler(),
            .parent_based, .parentbased_always_off, .parentbased_traceidratio => self.parent.sampler(),
        };
        return self;
    }
};

pub const TracerProvider = struct {
    allocator: std.mem.Allocator,
    config: TraceConfig,
    sampler: Sampler,
    id_generator: id_mod.IdGenerator,
    clock: clock_mod.Clock,
    resource: *Resource,
    /// The provider owns this when no caller-supplied resource is provided.
    owns_resource: bool,
    processors: []exp.SpanProcessor,
    /// Heap-allocated so the processor's internal `ctx` pointer stays
    /// valid even if the TracerProvider value is moved. Tagged union:
    /// `default_exporter` paths default to `.batch` per ADR-0003;
    /// callers who want the legacy synchronous Simple path provide
    /// their own SimpleSpanProcessor via the `processors` field.
    default_processor: DefaultProcessor = .none,
    default_random: ?*id_mod.Random = null,
    /// SpanState reuse pool. See ADR-0001. Heap-allocated so the
    /// recycler's `ctx` pointer stays valid if the TracerProvider
    /// value is moved.
    pool: *span_pool.Pool,
    /// GAP-EXPORTER-FACTORY (#4): when the provider is built via
    /// `initFromConfig`, the factory-allocated exporter is stored here
    /// so `deinit` can free it. Stays `null` for the legacy
    /// manually-wired-`default_exporter` path so existing callers don't
    /// see a behaviour change.
    owned_exporter: ?exporter_factory.OwnedSpanExporter = null,
    /// Set by `initFromConfig`; `sampler` points into it.
    owned_sampler: ?*ConfiguredSampler = null,

    pub const DefaultProcessor = union(enum) {
        none,
        simple: *exp.SimpleSpanProcessor,
        batch: *exp.BatchSpanProcessor,
    };

    pub fn init(allocator: std.mem.Allocator, config: TraceConfig) !TracerProvider {
        var owns_resource = false;
        var resource_ptr: *Resource = undefined;
        if (config.resource) |r| {
            resource_ptr = r;
        } else {
            resource_ptr = try resource_mod.createDefault(allocator);
            owns_resource = true;
        }
        errdefer if (owns_resource) {
            resource_ptr.deinit();
            allocator.destroy(resource_ptr);
        };

        const pool_ptr = try allocator.create(span_pool.Pool);
        errdefer allocator.destroy(pool_ptr);
        pool_ptr.* = span_pool.Pool.init(allocator);

        var self: TracerProvider = .{
            .allocator = allocator,
            .config = config,
            .sampler = config.sampler orelse alwaysOn(),
            .id_generator = undefined,
            .clock = config.clock,
            .resource = resource_ptr,
            .owns_resource = owns_resource,
            .processors = &.{},
            .pool = pool_ptr,
        };

        if (config.id_generator) |g| {
            self.id_generator = g;
        } else {
            const random = try allocator.create(id_mod.Random);
            // GAP-SEC-H-5: seed from the OS CSPRNG so that processes and
            // TracerProvider instances do not repeat each other's IDs. The
            // previous hardcoded 0xC0DE_C0DE made every run produce the
            // same IDs. They are random enough to be unique, but not
            // secret: an observer may compute further IDs from a few.
            random.* = id_mod.Random.initFromCsprng();
            self.default_random = random;
            self.id_generator = random.generator();
        }
        errdefer if (self.default_random) |random| allocator.destroy(random);

        if (config.processors.len > 0) {
            const owned = try allocator.alloc(exp.SpanProcessor, config.processors.len);
            @memcpy(owned, config.processors);
            self.processors = owned;
        } else if (config.default_exporter) |exporter| {
            // ADR-0003: default to BatchSpanProcessor. Callers who
            // want the synchronous Simple path supply their own
            // SimpleSpanProcessor via `processors`.
            const bsp = try exp.BatchSpanProcessor.init(allocator, exporter, resource_ptr, config.bsp_options);
            errdefer bsp.deinit();
            self.default_processor = .{ .batch = bsp };
            const owned = try allocator.alloc(exp.SpanProcessor, 1);
            owned[0] = bsp.processor();
            self.processors = owned;
        } else {
            self.processors = try allocator.alloc(exp.SpanProcessor, 0);
        }

        return self;
    }

    /// `shutdown`, and release the memory. The same applies to its caller, and
    /// no thread may start or end a span of this provider any more.
    pub fn deinit(self: *TracerProvider) void {
        self.shutdown();
        // Before the pool: spans still queued or being exported go back to it.
        switch (self.default_processor) {
            .none => {},
            .simple => |sp| self.allocator.destroy(sp),
            .batch => |bsp| bsp.deinit(),
        }
        // Drain the pool BEFORE freeing the pool struct so any
        // pooled SpanStates run their final deinit while the
        // child allocator is still valid.
        self.pool.deinit();
        self.allocator.destroy(self.pool);
        self.allocator.free(self.processors);
        // Order: free the factory-allocated exporter LAST among the
        // export-pipeline pieces so the processor's `shutdown` can
        // observe a live exporter. By this point all processors have
        // shut down and we hold the only reference.
        if (self.owned_exporter) |*owned| owned.deinit();
        self.owned_exporter = null;
        if (self.owned_sampler) |s| self.allocator.destroy(s);
        self.owned_sampler = null;
        if (self.default_random) |r| self.allocator.destroy(r);
        if (self.owns_resource) {
            self.resource.deinit();
            self.allocator.destroy(self.resource);
        }
    }

    /// Build a `TracerProvider` from a resolved `Config`.
    ///
    /// GAP-EXPORTER-FACTORY (#4). Constructs the right exporter from
    /// `cfg.traces.exporter` + `cfg.traces.otlp` via the
    /// `exporter_factory`, then wires everything via the existing
    /// `init(allocator, TraceConfig)` path. The resulting provider
    /// owns the factory-allocated exporter and frees it on `deinit`.
    ///
    /// When `cfg.traces.exporter == .none`, the provider has no
    /// processors and span exports become a runtime no-op (matches the
    /// behaviour of leaving `default_exporter = null` on a manual
    /// `init` call).
    ///
    /// The sampler comes from `cfg.traces.sampler` and `sampler_arg`, the
    /// resource from `cfg.service_name` and `cfg.resource_attributes` on top
    /// of the SDK defaults, and the batch settings from `cfg.bsp`
    /// (`OTEL_BSP_*`; GAP-ENV-BSP, #33). `cfg.bsp.schedule_delay_ms` needs a
    /// build with `-Dotel_use_devnw_pool=true`; `cfg.bsp.export_timeout_ms`
    /// is not enforced.
    ///
    /// `cfg` is only read during the call. The provider and its exporter
    /// copy what they keep, so the Config may be freed before the provider.
    pub fn initFromConfig(allocator: std.mem.Allocator, cfg: *const config_mod.Config) !TracerProvider {
        var owned = try exporter_factory.spanExporterFromConfig(allocator, cfg);
        errdefer if (owned) |*o| o.deinit();
        const resource = try resource_mod.createFromSettings(allocator, cfg.service_name, cfg.resource_attributes, cfg.resourceAttributesEncoding());
        errdefer {
            resource.deinit();
            allocator.destroy(resource);
        }
        const configured = try ConfiguredSampler.create(allocator, cfg.traces.sampler, cfg.traces.sampler_arg);
        errdefer allocator.destroy(configured);

        const bsp = cfg.bsp.normalized();
        const trace_cfg: TraceConfig = .{
            .resource = resource,
            .sampler = configured.sampler,
            .default_exporter = if (owned) |o| o.exporter else null,
            .bsp_options = .{
                .schedule_delay_ms = bsp.schedule_delay_ms,
                .export_timeout_ms = bsp.export_timeout_ms,
                .max_queue_size = bsp.max_queue_size,
                .max_export_batch_size = bsp.max_export_batch_size,
                .async_workers = 1,
            },
            .disabled = cfg.disabled,
        };
        var self = try init(allocator, trace_cfg);
        // Ownership transfer: provider now owns the bundle's lifetime.
        // Move the optional out of the local so the errdefer above
        // doesn't re-deinit it.
        self.owned_exporter = owned;
        owned = null;
        self.owns_resource = true;
        self.owned_sampler = configured;
        return self;
    }

    /// Export what is queued, for up to `time_limit.shutdown_timeout_ms`, and
    /// close the exporters. What is left then is dropped, as is everything
    /// after a collector let an export time out.
    ///
    /// It takes longer when an exporter ignores the time limit, because that
    /// still uses the spans. Must not be called by an exporter or a processor
    /// in `onEnd`: it would wait for its own caller for ever.
    pub fn shutdown(self: *TracerProvider) void {
        const scope = time_limit.start(time_limit.shutdown_timeout_ms);
        defer scope.end();
        for (self.processors) |p| p.shutdown();
    }

    /// Export what is queued. `timeout_ms` limits all of it together; spans
    /// that were not reached stay queued. Returns the first error of a
    /// processor after all of them had their turn.
    pub fn forceFlush(self: *TracerProvider, timeout_ms: u64) !void {
        const scope = time_limit.start(timeout_ms);
        defer scope.end();
        var failure: ?anyerror = null;
        for (self.processors) |p| p.forceFlush(time_limit.remainingMs(time_limit.current())) catch |err| {
            failure = failure orelse err;
        };
        if (failure) |err| return err;
    }

    pub fn tracer(self: *TracerProvider, scope: trace_api.InstrumentationScope) trace_api.Tracer {
        if (comptime @import("build_options").otel_disabled) return .{ .scope = scope };
        if (self.config.disabled) return .{ .scope = scope };
        return .{
            .ctx = self,
            .scope = scope,
            .startSpanFn = startSpan,
        };
    }
};

fn startSpan(ctx: ?*anyopaque, scope: trace_api.InstrumentationScope, parent: ctx_mod.Context, name: []const u8, opts: trace_api.SpanOptions) anyerror!trace_api.Span {
    const self: *TracerProvider = @ptrCast(@alignCast(ctx.?));

    // Inherit trace id from parent when present, otherwise generate a fresh one.
    const parent_sc = parent.activeSpanContext();
    const trace_id = if (parent_sc) |psc| psc.trace_id else self.id_generator.nextTraceId();
    const span_id = self.id_generator.nextSpanId();

    const decision = self.sampler.shouldSample(parent, trace_id, name, opts.kind);
    var sc: ctx_mod.SpanContext = .{
        .trace_id = trace_id,
        .span_id = span_id,
        .flags = .{ .sampled = decision.decision == .record_and_sample },
    };
    if (decision.trace_state) |ts| sc.trace_state = ts;

    if (decision.decision == .drop) {
        return trace_api.Span{ .state = null, .sc = sc };
    }

    const start_ns = opts.start_unix_nano orelse self.clock.now();
    var state = blk: {
        if (self.pool.tryAcquire()) |reused| {
            // Reseat fields that are bound to this span's identity.
            // The `recycle()` path already cleared the previous
            // span's transient state and reset the arena/attributes,
            // so we just need to re-prime them.
            const child = reused.arena.child_allocator;
            reused.name = try child.dupe(u8, name);
            reused.sc = sc;
            reused.start_unix_nano = start_ns;
            reused.instrumentation_scope = scope;
            // Pool entries already have recycler set; no change needed.
            break :blk reused;
        }
        const fresh = try trace_api.SpanState.init(self.allocator, name, sc, scope, start_ns);
        fresh.recycler = self.pool.recycler();
        break :blk fresh;
    };
    state.kind = opts.kind;
    if (parent_sc) |psc| state.parent_span_id = psc.span_id;

    for (opts.initial_attributes) |entry| {
        state.attributes.put(entry.key, entry.value) catch {};
    }
    for (opts.links) |link| {
        try state.links.append(self.allocator, link);
    }

    // Wire processors via the `on_end` callback.
    if (self.processors.len > 0) {
        state.on_end_ctx = self;
        state.on_end = onSpanEnd;
    }

    return trace_api.Span{ .state = state, .sc = sc };
}

fn onSpanEnd(ctx: ?*anyopaque, span: *trace_api.SpanState) void {
    const self: *TracerProvider = @ptrCast(@alignCast(ctx.?));
    if (self.processors.len == 0) {
        span.recycle();
        return;
    }
    if (self.processors.len == 1) {
        // Hand ownership off to the single processor; processor frees the state.
        self.processors[0].onEnd(span);
        return;
    }
    // Multiple processors: each gets to read the span. The first processor
    // takes ownership; subsequent processors receive the same pointer but
    // must not free it. (Per spec, processors are read-only after the
    // first.) The exporter pipeline frees state once exported.
    for (self.processors[1..]) |p| p.onEnd(span);
    self.processors[0].onEnd(span);
}

test "alwaysOff sampler returns a non-recording span" {
    var resource = try @import("resource.zig").defaultResource(std.testing.allocator);
    defer resource.deinit();
    var tp = try TracerProvider.init(std.testing.allocator, .{
        .sampler = alwaysOff(),
        .resource = &resource,
    });
    defer tp.deinit();
    const t = tp.tracer(.{ .name = "test" });
    const s = try t.startSpan(.empty(), "ignored", .{});
    try std.testing.expect(!s.isRecording());
    s.end(null);
}

test "trace id ratio sampler boundaries" {
    var ratio_zero = TraceIdRatio.init(0.0);
    const s_zero = ratio_zero.sampler();
    try std.testing.expectEqual(SamplingDecision.drop, s_zero.shouldSample(.empty(), id_mod.TraceId.invalid, "x", .internal).decision);

    var ratio_one = TraceIdRatio.init(1.0);
    const s_one = ratio_one.sampler();
    const tid: id_mod.TraceId = .{ .bytes = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f } };
    try std.testing.expectEqual(SamplingDecision.record_and_sample, s_one.shouldSample(.empty(), tid, "x", .internal).decision);
}
