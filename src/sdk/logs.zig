// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// Logs SDK — LoggerProvider, simple/batch processors, and trace
// correlation. Records flow Logger -> LogProcessor -> LogExporter.

const std = @import("std");
const time_limit = @import("../internal/time_limit.zig");
const logs_api = @import("../api/logs.zig");
const trace_api = @import("../api/trace.zig");
const ctx_mod = @import("../api/context.zig");
const resource_mod = @import("resource.zig");
const Resource = resource_mod.Resource;
const exp = @import("export.zig");
const config_mod = @import("config.zig");
const exporter_factory = @import("exporter_factory.zig");

pub const LogsConfig = struct {
    resource: ?*Resource = null,
    processors: []const exp.LogProcessor = &.{},
    default_exporter: ?exp.LogExporter = null,
    /// Runtime kill-switch. When `true`, `logger()` returns an API-layer
    /// noop Logger so every `emit` call collapses to a no-op without
    /// hitting the processor chain. Mirrors the comptime
    /// `-Dotel_disabled=true` flag at runtime; the comptime flag still
    /// wins when set.
    disabled: bool = false,
};

pub const SimpleLogProcessor = struct {
    allocator: std.mem.Allocator,
    exporter: exp.LogExporter,
    resource_ref: *const Resource,
    failures: exp.ExportFailures = .{},
    serial: exp.SerialExport = .{},

    pub fn init(allocator: std.mem.Allocator, exporter: exp.LogExporter, resource_ref: *const Resource) SimpleLogProcessor {
        return .{ .allocator = allocator, .exporter = exporter, .resource_ref = resource_ref };
    }

    pub fn processor(self: *SimpleLogProcessor) exp.LogProcessor {
        return .{ .ctx = self, .onEmitFn = simpleEmit, .forceFlushFn = simpleFlush, .shutdownFn = simpleShutdown };
    }
};

fn simpleEmit(ctx: ?*anyopaque, record: logs_api.LogRecord) void {
    const self: *SimpleLogProcessor = @ptrCast(@alignCast(ctx.?));
    // QN-NEW-1 / QN2-3: stamp the active span's trace/span IDs onto the
    // record. When driven via `LoggerProvider.onEmit` this is a redundant
    // no-op (onEmit already correlated, and `correlate` is fill-if-empty so
    // it never re-stamps). It is kept INTENTIONALLY for the standalone path:
    // a `SimpleLogProcessor` wired directly to an exporter (without a
    // LoggerProvider) still correlates here. `correlate` is a no-op without
    // an active span, so already-correlated records keep their IDs.
    var rec = record;
    correlate(ctx_mod.current(), &rec);
    const turn = self.serial.beginExport(&self.failures) orelse return;
    defer turn.end();
    var data = [1]exp.LogData{.{ .record = rec, .instrumentation_scope = rec.scope, .resource = self.resource_ref }};
    self.failures.check(self.exporter.exportLogs(&data));
}

fn simpleFlush(ctx: ?*anyopaque, timeout_ms: u64) anyerror!void {
    const self: *SimpleLogProcessor = @ptrCast(@alignCast(ctx.?));
    return self.serial.flush(&self.failures, self.exporter, timeout_ms);
}

fn simpleShutdown(ctx: ?*anyopaque) void {
    const self: *SimpleLogProcessor = @ptrCast(@alignCast(ctx.?));
    if (!self.serial.close(&self.failures, "log records")) return;
    self.exporter.shutdown();
}

pub const LoggerProvider = struct {
    allocator: std.mem.Allocator,
    config: LogsConfig,
    resource: *Resource,
    owns_resource: bool,
    processors: []exp.LogProcessor,
    /// Heap-allocated so its internal `ctx` pointer survives the
    /// `LoggerProvider` value being moved by the caller.
    default_processor: ?*SimpleLogProcessor = null,
    /// GAP-EXPORTER-FACTORY (#4): when the provider is built via
    /// `initFromConfig`, the factory-allocated exporter is stored here
    /// so `deinit` can free it. Stays `null` for the legacy
    /// manually-wired path so existing callers don't see a behaviour
    /// change.
    owned_exporter: ?exporter_factory.OwnedLogExporter = null,

    pub fn init(allocator: std.mem.Allocator, config: LogsConfig) !LoggerProvider {
        var owns = false;
        var resource_ptr: *Resource = undefined;
        if (config.resource) |r| {
            resource_ptr = r;
        } else {
            resource_ptr = try resource_mod.createDefault(allocator);
            owns = true;
        }
        errdefer if (owns) {
            resource_ptr.deinit();
            allocator.destroy(resource_ptr);
        };
        var self: LoggerProvider = .{
            .allocator = allocator,
            .config = config,
            .resource = resource_ptr,
            .owns_resource = owns,
            .processors = &.{},
        };
        if (config.processors.len > 0) {
            const owned = try allocator.alloc(exp.LogProcessor, config.processors.len);
            @memcpy(owned, config.processors);
            self.processors = owned;
        } else if (config.default_exporter) |exporter| {
            const lp = try allocator.create(SimpleLogProcessor);
            errdefer allocator.destroy(lp);
            lp.* = SimpleLogProcessor.init(allocator, exporter, resource_ptr);
            self.default_processor = lp;
            const owned = try allocator.alloc(exp.LogProcessor, 1);
            owned[0] = lp.processor();
            self.processors = owned;
        } else {
            self.processors = try allocator.alloc(exp.LogProcessor, 0);
        }
        return self;
    }

    /// Must not be called by an exporter.
    pub fn deinit(self: *LoggerProvider) void {
        {
            const scope = time_limit.start(time_limit.shutdown_timeout_ms);
            defer scope.end();
            for (self.processors) |p| p.shutdown();
        }
        // Called by the exporter, which still uses all of this: leak it.
        if (self.default_processor) |lp| if (lp.serial.turns.isMine()) return;
        self.allocator.free(self.processors);
        if (self.default_processor) |lp| self.allocator.destroy(lp);
        // Free the factory-allocated exporter LAST so processors can
        // observe a live exporter through their `shutdown` path.
        if (self.owned_exporter) |*owned| owned.deinit();
        self.owned_exporter = null;
        if (self.owns_resource) {
            self.resource.deinit();
            self.allocator.destroy(self.resource);
        }
    }

    /// Build a `LoggerProvider` from a resolved `Config`.
    ///
    /// GAP-EXPORTER-FACTORY (#4). Constructs the right exporter from
    /// `cfg.logs.exporter` + `cfg.logs.otlp` via the `exporter_factory`,
    /// then runs the standard `init` path which wires a
    /// `SimpleLogProcessor` around the exporter when `processors` is
    /// empty. The provider owns the factory-allocated exporter and
    /// frees it on `deinit`.
    ///
    /// When `cfg.logs.exporter == .none`, the provider has no
    /// processors and emits become a runtime no-op (matches the
    /// behaviour of leaving `default_exporter = null` on a manual
    /// `init` call).
    ///
    /// The resource comes from `cfg.service_name` and
    /// `cfg.resource_attributes` on top of the SDK defaults. Records are
    /// exported one by one; there is no batch processor, so `OTEL_BLRP_*`
    /// is not supported. `cfg` may be freed before the provider.
    pub fn initFromConfig(allocator: std.mem.Allocator, cfg: *const config_mod.Config) !LoggerProvider {
        var owned = try exporter_factory.logExporterFromConfig(allocator, cfg);
        errdefer if (owned) |*o| o.deinit();
        const resource = try resource_mod.createFromSettings(allocator, cfg.service_name, cfg.resource_attributes, cfg.resourceAttributesEncoding());
        errdefer {
            resource.deinit();
            allocator.destroy(resource);
        }

        const logs_cfg: LogsConfig = .{
            .resource = resource,
            .default_exporter = if (owned) |o| o.exporter else null,
            .disabled = cfg.disabled,
        };
        var self = try init(allocator, logs_cfg);
        self.owned_exporter = owned;
        owned = null;
        self.owns_resource = true;
        return self;
    }

    pub fn forceFlush(self: *LoggerProvider, timeout_ms: u64) !void {
        const scope = time_limit.start(timeout_ms);
        defer scope.end();
        var failure: ?anyerror = null;
        for (self.processors) |p| p.forceFlush(time_limit.remainingMs(time_limit.current())) catch |err| {
            failure = failure orelse err;
        };
        if (failure) |err| return err;
    }

    pub fn logger(self: *LoggerProvider, scope: trace_api.InstrumentationScope) logs_api.Logger {
        if (comptime @import("build_options").otel_disabled) return .{ .scope = scope };
        if (self.config.disabled) return .{ .scope = scope };
        return .{
            .ctx = self,
            .scope = scope,
            .emitFn = onEmit,
        };
    }
};

fn onEmit(ctx: ?*anyopaque, record: logs_api.LogRecord) void {
    const self: *LoggerProvider = @ptrCast(@alignCast(ctx.?));
    // QN-NEW-1: correlate on the primary emit path before fan-out so every
    // processor (not only SimpleLogProcessor) sees the active span's IDs.
    // `correlate` is fill-if-empty + no-op without an active span, so this
    // neither clobbers bridge-stamped IDs nor invents IDs out of thin air.
    var rec = record;
    correlate(ctx_mod.current(), &rec);
    for (self.processors) |p| p.onEmit(rec);
}

/// Apply trace correlation — copies the active span's IDs into the record.
///
/// Fill-if-empty: a record that already carries a valid trace_id (e.g. one
/// the std.log/event bridge stamped from an explicit SpanContext, or that a
/// caller set by hand) is left untouched. Only records with an invalid
/// trace_id pick up the active span's IDs. This keeps the call idempotent
/// and lets the primary emit path (`onEmit`/`simpleEmit`) correlate without
/// clobbering an already-correlated record. No active span => no-op, so
/// uncorrelated records stay invalid (QN-NEW-1).
pub fn correlate(parent: ctx_mod.Context, record: *logs_api.LogRecord) void {
    if (parent.activeSpanContext()) |sc| {
        record.applyTrace(sc.trace_id, sc.span_id, sc.flags);
    }
}

test "logger provider dispatches to processor" {
    const Captured = struct {
        var records: std.ArrayList(logs_api.LogRecord) = .empty;
        var alloc: std.mem.Allocator = undefined;

        fn capture(_: ?*anyopaque, items: []const exp.LogData) anyerror!exp.SpanExportResult {
            for (items) |it| try records.append(alloc, it.record);
            return .success;
        }

        fn shutdown(_: ?*anyopaque) void {}
        fn flush(_: ?*anyopaque, _: u64) anyerror!void {}
    };
    Captured.alloc = std.testing.allocator;
    Captured.records = .empty;
    defer Captured.records.deinit(std.testing.allocator);

    var resource = try @import("resource.zig").defaultResource(std.testing.allocator);
    defer resource.deinit();
    const exporter: exp.LogExporter = .{
        .ctx = null,
        .exportFn = Captured.capture,
        .shutdownFn = Captured.shutdown,
        .forceFlushFn = Captured.flush,
    };
    var lp = try LoggerProvider.init(std.testing.allocator, .{ .resource = &resource, .default_exporter = exporter });
    defer lp.deinit();
    const lg = lp.logger(.{ .name = "test" });
    lg.emit(.{ .severity = .info, .body = .{ .string = "hello" } });
    try std.testing.expectEqual(@as(usize, 1), Captured.records.items.len);
}
