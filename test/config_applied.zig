// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// ENG-8138: settings resolved into `Config` must reach the providers.
//
// Every test starts from environment variables (or a code override), builds
// a provider with `initFromConfig`, frees the Config, and then looks at what
// is exported. Spans go to the in-memory exporter; resources are read from
// the OTLP request body handed to a fake transport. Nothing uses a network.

const std = @import("std");
const otel = @import("otel");
const build_options = @import("build_options");
const loopback = @import("tls_test_helpers.zig");

const allocator = std.testing.allocator;
const config = otel.sdk.config;
const Config = config.Config;
const Context = otel.api.context.Context;
const TracerProvider = otel.sdk.trace.TracerProvider;
const MeterProvider = otel.sdk.metrics.MeterProvider;
const LoggerProvider = otel.sdk.logs.LoggerProvider;
const OtlpHttpExporter = otel.exporters.otlp_http.OtlpHttpExporter;
const Recorder = otel.exporters.in_memory.Recorder;

const Var = struct { []const u8, []const u8 };

fn resolveEnv(vars: []const Var, overrides: ?Config) !Config {
    var env_map = config.EnvMap.init(allocator);
    defer env_map.deinit();
    for (vars) |v| try env_map.put(v[0], v[1]);
    return config.resolveWithEnvMap(allocator, overrides, &env_map);
}

// ---- Traces: samplers ------------------------------------------------

const TraceId = otel.internal.id.TraceId;
const SpanId = otel.internal.id.SpanId;

/// Trace ids whose sampling value (low 8 bytes, little endian) sits at
/// 0, 1/4, 1/2 and 3/4 of the range.
const quarter_ids = [_]TraceId{ quarterId(0x00), quarterId(0x40), quarterId(0x80), quarterId(0xc0) };

fn quarterId(top: u8) TraceId {
    var bytes = [_]u8{1} ** 8 ++ [_]u8{0} ** 8;
    bytes[15] = top;
    return .{ .bytes = bytes };
}

fn remoteParent(sampled: bool) Context {
    return Context.empty().withSpanContext(.{
        .trace_id = quarterId(0x40),
        .span_id = .{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8 } },
        .flags = .{ .sampled = sampled },
        .is_remote = true,
    });
}

/// Start one span under each parent and return how many were exported.
fn exportedSpans(vars: []const Var, overrides: ?Config, parents: []const Context) !usize {
    var cfg = try resolveEnv(vars, overrides);
    cfg.traces.exporter = .in_memory;
    var tp = blk: {
        defer cfg.deinit(allocator);
        break :blk try TracerProvider.initFromConfig(allocator, &cfg);
    };
    defer tp.deinit();

    var ids = otel.internal.id.Sequence.init(&quarter_ids, &.{SpanId{ .bytes = .{ 8, 7, 6, 5, 4, 3, 2, 1 } }});
    tp.id_generator = ids.generator();

    const tracer = tp.tracer(.{ .name = "eng-8138" });
    for (parents) |parent| {
        const span = try tracer.startSpan(parent, "work", .{});
        span.end(null);
    }
    try tp.forceFlush(30_000);
    const recorder: *Recorder = @ptrCast(@alignCast(tp.owned_exporter.?.state.?));
    return recorder.spans.items.len;
}

const four_roots = [_]Context{ .empty(), .empty(), .empty(), .empty() };

test "always_off exports no spans, always_on exports all" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    try std.testing.expectEqual(0, try exportedSpans(&.{.{ "OTEL_TRACES_SAMPLER", "always_off" }}, null, &four_roots));
    try std.testing.expectEqual(4, try exportedSpans(&.{.{ "OTEL_TRACES_SAMPLER", "always_on" }}, null, &four_roots));
    try std.testing.expectEqual(4, try exportedSpans(&.{}, null, &four_roots));
}

test "traceidratio samples the configured share and ignores the parent" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    const cases = [_]struct { []const u8, usize }{ .{ "0", 0 }, .{ "0.3", 2 }, .{ "0.6", 3 }, .{ "1", 4 } };
    for (cases) |case| {
        const vars = [_]Var{ .{ "OTEL_TRACES_SAMPLER", "traceidratio" }, .{ "OTEL_TRACES_SAMPLER_ARG", case[0] } };
        try std.testing.expectEqual(case[1], try exportedSpans(&vars, null, &four_roots));
    }
    const none = [_]Var{ .{ "OTEL_TRACES_SAMPLER", "traceidratio" }, .{ "OTEL_TRACES_SAMPLER_ARG", "0" } };
    try std.testing.expectEqual(0, try exportedSpans(&none, null, &.{remoteParent(true)}));
}

test "parent-based samplers follow the parent and use their own root sampler" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    const cases = [_]struct { sampler: []const u8, arg: []const u8, roots: usize }{
        .{ .sampler = "parentbased_always_on", .arg = "", .roots = 4 },
        .{ .sampler = "parentbased_always_off", .arg = "", .roots = 0 },
        .{ .sampler = "parentbased_traceidratio", .arg = "0.6", .roots = 3 },
        .{ .sampler = "parentbased_traceidratio", .arg = "0", .roots = 0 },
    };
    for (cases) |case| {
        const vars = [_]Var{ .{ "OTEL_TRACES_SAMPLER", case.sampler }, .{ "OTEL_TRACES_SAMPLER_ARG", case.arg } };
        try std.testing.expectEqual(case.roots, try exportedSpans(&vars, null, &four_roots));
        try std.testing.expectEqual(1, try exportedSpans(&vars, null, &.{remoteParent(true)}));
        try std.testing.expectEqual(0, try exportedSpans(&vars, null, &.{remoteParent(false)}));
    }
}

/// Export a local span under a remote parent plus a child of that span.
fn exportedFamily(sampler: []const u8, parent_sampled: bool) !usize {
    var cfg = try resolveEnv(&.{.{ "OTEL_TRACES_SAMPLER", sampler }}, null);
    defer cfg.deinit(allocator);
    cfg.traces.exporter = .in_memory;
    var tp = try TracerProvider.initFromConfig(allocator, &cfg);
    defer tp.deinit();

    const tracer = tp.tracer(.{ .name = "eng-8138" });
    const local = try tracer.startSpan(remoteParent(parent_sampled), "local", .{});
    const child = try tracer.startSpan(Context.empty().withSpan(local), "child", .{});
    // The trace continues through the local span, recorded or not.
    try std.testing.expectEqual(quarterId(0x40), child.context().trace_id);
    try std.testing.expectEqual(parent_sampled, child.context().flags.sampled);
    child.end(null);
    local.end(null);
    try tp.forceFlush(30_000);
    const recorder: *Recorder = @ptrCast(@alignCast(tp.owned_exporter.?.state.?));
    return recorder.spans.items.len;
}

test "parent-based samplers follow local parents too" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    // Each root sampler would decide the opposite.
    try std.testing.expectEqual(2, try exportedFamily("parentbased_always_off", true));
    try std.testing.expectEqual(0, try exportedFamily("parentbased_always_on", false));
}

test "sampler names are matched without regard to case, unknown ones are ignored" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    try std.testing.expectEqual(0, try exportedSpans(&.{.{ "OTEL_TRACES_SAMPLER", "ALWAYS_OFF" }}, null, &four_roots));
    try std.testing.expectEqual(4, try exportedSpans(&.{.{ "OTEL_TRACES_SAMPLER", "sometimes" }}, null, &four_roots));
}

test "an invalid sampler argument behaves as if it were not set" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    for ([_][]const u8{ "", "abc", "1.5", "-0.1", "nan", "inf" }) |arg| {
        const vars = [_]Var{ .{ "OTEL_TRACES_SAMPLER", "traceidratio" }, .{ "OTEL_TRACES_SAMPLER_ARG", arg } };
        try std.testing.expectEqual(4, try exportedSpans(&vars, null, &four_roots));
    }
}

test "a sampler set in code wins over the environment" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    const vars = [_]Var{ .{ "OTEL_TRACES_SAMPLER", "traceidratio" }, .{ "OTEL_TRACES_SAMPLER_ARG", "1" } };
    try std.testing.expectEqual(0, try exportedSpans(&vars, .{ .traces = .{ .sampler = .always_off } }, &four_roots));
    try std.testing.expectEqual(2, try exportedSpans(&vars, .{ .traces = .{ .sampler_arg = 0.3 } }, &four_roots));
}

test "a zero batch size from the environment does not hang the flush" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    const vars = [_]Var{ .{ "OTEL_BSP_MAX_EXPORT_BATCH_SIZE", "0" }, .{ "OTEL_BSP_MAX_QUEUE_SIZE", "0" } };
    try std.testing.expectEqual(4, try exportedSpans(&vars, null, &four_roots));
}

// ---- Resource, endpoint and headers on the wire ------------------------

/// Fake OTLP/HTTP transport. `CustomFn` has no context argument, so the last
/// request is kept in a global; tests in one binary run one after another.
const Wire = struct {
    var mutex: otel_mutex = .{};
    var body: std.ArrayList(u8) = .empty;
    var endpoint: std.ArrayList(u8) = .empty;
    var headers: std.ArrayList(u8) = .empty;
    var requests: usize = 0;

    const otel_mutex = struct {
        inner: std.Io.Mutex = .init,
        fn lock(self: *@This()) void {
            self.inner.lockUncancelable(io());
        }
        fn unlock(self: *@This()) void {
            self.inner.unlock(io());
        }
    };

    fn send(
        _: std.mem.Allocator,
        to: []const u8,
        _: []const u8,
        header_list: ?[]const u8,
        _: []const u8,
        payload: []const u8,
        _: u64,
    ) anyerror!otel.exporters.otlp_http.TransportResult {
        mutex.lock();
        defer mutex.unlock();
        try replace(&body, payload);
        try replace(&endpoint, to);
        try replace(&headers, header_list orelse "");
        requests += 1;
        return .{ .status = 200, .body = "" };
    }

    fn replace(list: *std.ArrayList(u8), bytes: []const u8) !void {
        list.clearRetainingCapacity();
        try list.appendSlice(allocator, bytes);
    }

    fn reset() void {
        for ([_]*std.ArrayList(u8){ &body, &endpoint, &headers }) |list| {
            list.deinit(allocator);
            list.* = .empty;
        }
        requests = 0;
    }

    /// Route a factory-built exporter through this transport.
    fn attach(owned_state: ?*anyopaque) void {
        const exporter: *OtlpHttpExporter = @ptrCast(@alignCast(owned_state.?));
        exporter.transport = .{ .custom = send };
    }
};

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Look for the protobuf `KeyValue{key, AnyValue{string_value}}` of a string
/// attribute. Lengths stay below 128, so each fits in one byte.
fn hasAttribute(body: []const u8, key: []const u8, value: []const u8) !bool {
    const kv = try std.fmt.allocPrint(allocator, "\x0a{c}{s}\x12{c}\x0a{c}{s}", .{
        @as(u8, @intCast(key.len)),       key,
        @as(u8, @intCast(value.len + 2)), @as(u8, @intCast(value.len)),
        value,
    });
    defer allocator.free(kv);
    return std.mem.indexOf(u8, body, kv) != null;
}

fn expectAttribute(key: []const u8, value: []const u8) !void {
    errdefer std.debug.print("no attribute {s}={s} in the exported request\n", .{ key, value });
    try std.testing.expect(try hasAttribute(Wire.body.items, key, value));
}

const Signal = enum { traces, metrics, logs };

/// Build the provider for `signal`, free the Config, then export one item.
fn exportOne(signal: Signal, vars: []const Var, overrides: ?Config) !void {
    var cfg = try resolveEnv(vars, overrides);
    var cfg_live = true;
    defer if (cfg_live) cfg.deinit(allocator);
    cfg.traces.exporter = .otlp_http;
    cfg.metrics.exporter = .otlp_http;
    cfg.logs.exporter = .otlp_http;

    switch (signal) {
        .traces => {
            var tp = try TracerProvider.initFromConfig(allocator, &cfg);
            defer tp.deinit();
            Wire.attach(tp.owned_exporter.?.state);
            cfg.deinit(allocator);
            cfg_live = false;
            const span = try tp.tracer(.{ .name = "eng-8138" }).startSpan(.empty(), "work", .{});
            span.end(null);
            try tp.forceFlush(30_000);
        },
        .metrics => {
            var mp = try MeterProvider.initFromConfig(allocator, &cfg);
            defer mp.deinit();
            Wire.attach(mp.owned_exporter.?.state);
            cfg.deinit(allocator);
            cfg_live = false;
            const counter = try mp.meter(.{ .name = "eng-8138" }).counter(.{ .name = "work", .kind = .counter });
            counter.add(1, &.{});
            try mp.forceFlush(30_000);
        },
        .logs => {
            var lp = try LoggerProvider.initFromConfig(allocator, &cfg);
            defer lp.deinit();
            Wire.attach(lp.owned_exporter.?.state);
            cfg.deinit(allocator);
            cfg_live = false;
            lp.logger(.{ .name = "eng-8138" }).emit(.{ .severity = .info, .body = .{ .string = "work" } });
            try lp.forceFlush(30_000);
        },
    }
}

const resource_vars = [_]Var{
    .{ "OTEL_SERVICE_NAME", "checkout" },
    .{ "OTEL_RESOURCE_ATTRIBUTES", "service.name=ignored,deployment.environment=staging,team=a%2Cb%3Dc" },
    .{ "OTEL_EXPORTER_OTLP_ENDPOINT", "http://collector.example.com:4318" },
    .{ "OTEL_EXPORTER_OTLP_HEADERS", "x-tenant=blue" },
};

fn expectConfiguredExport(signal: Signal) !void {
    if (build_options.otel_disabled) return error.SkipZigTest;
    defer Wire.reset();
    try exportOne(signal, &resource_vars, null);

    try std.testing.expect(Wire.requests > 0);
    try expectAttribute("service.name", "checkout");
    try expectAttribute("deployment.environment", "staging");
    try expectAttribute("team", "a,b=c");
    try expectAttribute("telemetry.sdk.name", "otel");
    try std.testing.expect(!try hasAttribute(Wire.body.items, "service.name", "ignored"));
    // Both are read from Config, which was freed before the export.
    try std.testing.expectEqualStrings("http://collector.example.com:4318", Wire.endpoint.items);
    try std.testing.expectEqualStrings("x-tenant=blue", Wire.headers.items);
}

test "exported traces carry the configured resource" {
    try expectConfiguredExport(.traces);
}

test "exported metrics carry the configured resource" {
    try expectConfiguredExport(.metrics);
}

test "exported logs carry the configured resource" {
    try expectConfiguredExport(.logs);
}

test "a service name set in code wins over the environment" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    defer Wire.reset();
    try exportOne(.traces, &resource_vars, .{ .service_name = "from-code" });
    try expectAttribute("service.name", "from-code");
}

test "malformed resource attributes are discarded as a whole" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    defer Wire.reset();
    try exportOne(.traces, &.{.{ "OTEL_RESOURCE_ATTRIBUTES", "deployment.environment=staging,team=50%zz" }}, null);
    try std.testing.expect(std.mem.indexOf(u8, Wire.body.items, "deployment.environment") == null);
    try expectAttribute("telemetry.sdk.name", "otel");
}

test "an unconfigured provider adds only the attributes the specification requires" {
    var cfg: Config = .{};
    defer cfg.deinit(allocator);
    var tp = try TracerProvider.initFromConfig(allocator, &cfg);
    defer tp.deinit();
    // telemetry.sdk.name, .language and .version, and service.name.
    try std.testing.expectEqual(4, tp.resource.attributes.count());
    try std.testing.expectEqualStrings("unknown_service", tp.resource.attributes.getString("service.name").?);
}

test "service.name from the resource attributes counts as the service name" {
    // Consumers fall back to their own default when `cfg.service_name` is
    // empty; without this the default would replace the configured name.
    var cfg = try resolveEnv(&.{.{ "OTEL_RESOURCE_ATTRIBUTES", "service.name=from-attributes" }}, null);
    defer cfg.deinit(allocator);
    try std.testing.expectEqualStrings("from-attributes", cfg.service_name);
}

// ---- Metrics: periodic export ------------------------------------------

test "pending metrics are exported when the provider is torn down" {
    if (build_options.otel_disabled) return error.SkipZigTest;
    defer Wire.reset();
    var cfg = try resolveEnv(&.{.{ "OTEL_METRICS_EXPORTER", "otlp" }}, null);
    defer cfg.deinit(allocator);
    {
        var mp = try MeterProvider.initFromConfig(allocator, &cfg);
        defer mp.deinit();
        Wire.attach(mp.owned_exporter.?.state);
        const counter = try mp.meter(.{ .name = "eng-8138" }).counter(.{ .name = "work", .kind = .counter });
        counter.add(1, &.{});
    }
    try std.testing.expectEqual(1, Wire.requests);
}

test "the metric interval follows the configured layers" {
    const cases = [_]struct { vars: []const Var, overrides: ?Config, interval: u64 }{
        .{ .vars = &.{}, .overrides = null, .interval = 60_000 },
        .{ .vars = &.{.{ "OTEL_METRIC_EXPORT_INTERVAL", "1500" }}, .overrides = null, .interval = 1_500 },
        .{ .vars = &.{.{ "OTEL_METRIC_EXPORT_INTERVAL", "0" }}, .overrides = null, .interval = 60_000 },
        .{ .vars = &.{.{ "OTEL_METRIC_EXPORT_INTERVAL", "1500" }}, .overrides = .{ .metrics = .{ .interval_ms = 700 } }, .interval = 700 },
        .{ .vars = &.{.{ "OTEL_METRIC_EXPORT_INTERVAL", "1500" }}, .overrides = .{ .metric_reader = .{ .export_interval_ms = 800 } }, .interval = 800 },
    };
    for (cases) |case| {
        var cfg = try resolveEnv(case.vars, case.overrides);
        defer cfg.deinit(allocator);
        cfg.metrics.exporter = .in_memory;
        var mp = try MeterProvider.initFromConfig(allocator, &cfg);
        defer mp.deinit();
        try std.testing.expectEqual(case.interval, mp.owned_reader.?.interval_ms);
    }
}

test "metrics are exported periodically only when an exporter was chosen" {
    const cases = [_]struct { vars: []const Var, periodic: bool }{
        // The default is stdout; a program that configures nothing must not
        // start writing metrics there.
        .{ .vars = &.{}, .periodic = false },
        .{ .vars = &.{.{ "OTEL_METRICS_EXPORTER", "console" }}, .periodic = true },
        .{ .vars = &.{.{ "OTEL_METRICS_EXPORTER", "none" }}, .periodic = false },
    };
    for (cases) |case| {
        var cfg = try resolveEnv(case.vars, null);
        defer cfg.deinit(allocator);
        var mp = try MeterProvider.initFromConfig(allocator, &cfg);
        defer mp.deinit();
        try std.testing.expectEqual(case.periodic, mp.owned_reader != null);
    }
}

/// Fake transport for the unattended export: signals the first request.
const FirstRequest = struct {
    var seen: std.Io.Event = .unset;

    fn send(_: std.mem.Allocator, _: []const u8, _: []const u8, _: ?[]const u8, _: []const u8, _: []const u8, _: u64) anyerror!otel.exporters.otlp_http.TransportResult {
        seen.set(io());
        return .{ .status = 200, .body = "" };
    }
};

test "metrics are exported without a flush, while instruments are created" {
    if (build_options.otel_disabled or @import("builtin").single_threaded) return error.SkipZigTest;
    var cfg = try resolveEnv(&.{ .{ "OTEL_METRICS_EXPORTER", "otlp" }, .{ "OTEL_METRIC_EXPORT_INTERVAL", "1" } }, null);
    defer cfg.deinit(allocator);
    var mp = try MeterProvider.initFromConfig(allocator, &cfg);
    defer mp.deinit();
    const exporter: *OtlpHttpExporter = @ptrCast(@alignCast(mp.owned_exporter.?.state.?));
    exporter.transport = .{ .custom = FirstRequest.send };

    // The reader thread walks the instrument list while it grows here.
    const meter = mp.meter(.{ .name = "eng-8138" });
    for (0..500) |_| {
        const counter = try meter.counter(.{ .name = "work", .kind = .counter });
        counter.add(1, &.{});
    }
    // Returns as soon as the reader exported; the limit only bounds a failure.
    try FirstRequest.seen.waitTimeout(io(), .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } });
}

test "YAML selects the sampler, service name and metric interval" {
    const yaml =
        \\service_name: from-yaml
        \\tracer_provider:
        \\  sampler: parentbased_traceidratio
        \\  sampler_arg: 0.25
        \\meter_provider:
        \\  interval: 2500
    ;
    const loaders = [_]*const fn (*Config, std.mem.Allocator, []const u8) anyerror!void{ inRepoYaml, devnwYaml };
    for (loaders[0..if (build_options.use_devnw_config) 2 else 1]) |load| {
        var cfg: Config = .{};
        defer cfg.deinit(allocator);
        try load(&cfg, allocator, yaml);
        try std.testing.expectEqualStrings("from-yaml", cfg.service_name);
        try std.testing.expectEqual(.parentbased_traceidratio, cfg.traces.sampler);
        try std.testing.expectEqual(0.25, cfg.traces.sampler_arg);
        try std.testing.expectEqual(2_500, cfg.effectiveMetricReader().export_interval_ms);
    }
}

fn inRepoYaml(cfg: *Config, a: std.mem.Allocator, source: []const u8) anyerror!void {
    return config.applyYamlString(cfg, a, source);
}

fn devnwYaml(cfg: *Config, a: std.mem.Allocator, source: []const u8) anyerror!void {
    return config.applyYamlStringDevnw(cfg, a, source);
}

test "OTEL_TRACES_EXPORTER=otlp reaches the configured endpoint" {
    // The real HTTP transport against a server in this process.
    if (build_options.otel_disabled or !build_options.use_devnw_tls or @import("builtin").single_threaded) return error.SkipZigTest;
    var server = try loopback.startLoopbackHttps(allocator);
    defer server.destroy();
    var buf: [64]u8 = undefined;

    var cfg = try resolveEnv(&.{.{ "OTEL_TRACES_EXPORTER", "otlp" }}, .{
        .traces = .{ .otlp = .{ .endpoint = try server.endpoint(&buf), .allow_loopback = true } },
    });
    defer cfg.deinit(allocator);
    var tp = try TracerProvider.initFromConfig(allocator, &cfg);
    defer tp.deinit();
    const span = try tp.tracer(.{ .name = "eng-8138" }).startSpan(.empty(), "work", .{});
    span.end(null);
    try tp.forceFlush(30_000);

    server.join();
    try std.testing.expectEqual(null, server.serverError());
    try std.testing.expect(server.bodyLen() > 0);
}

// ---- Code overrides and propagators --------------------------------------

test "every field set in code reaches the resolved config" {
    var cfg = try resolveEnv(&.{
        .{ "OTEL_EXPORTER_OTLP_ENDPOINT", "http://env.example.com:4318" },
        .{ "OTEL_BSP_MAX_QUEUE_SIZE", "10" },
    }, .{
        .log_level = .warn,
        .propagator = .b3,
        .traces = .{ .otlp = .{ .timeout_ms = 1_000, .headers = "a=b" } },
        .metrics = .{ .otlp = .{ .endpoint = "http://code.example.com:4318", .compression = .gzip } },
        .logs = .{ .otlp = .{ .endpoint = "http://127.0.0.1:4318", .allow_loopback = true, .protocol = .http_json } },
        .bsp = .{ .max_queue_size = 99 },
        .metric_reader = .{ .export_interval_ms = 5_000 },
    });
    defer cfg.deinit(allocator);

    try std.testing.expectEqual(.warn, cfg.log_level);
    try std.testing.expectEqual(.b3, cfg.propagator);
    try std.testing.expectEqual(1_000, cfg.traces.otlp.timeout_ms);
    try std.testing.expectEqualStrings("a=b", cfg.traces.otlp.headers.?);
    try std.testing.expectEqualStrings("http://env.example.com:4318", cfg.traces.otlp.endpoint);
    try std.testing.expectEqualStrings("http://code.example.com:4318", cfg.metrics.otlp.endpoint);
    try std.testing.expectEqual(.gzip, cfg.metrics.otlp.compression);
    try std.testing.expectEqualStrings("http://127.0.0.1:4318", cfg.logs.otlp.endpoint);
    try std.testing.expectEqual(.http_json, cfg.logs.otlp.protocol);
    try std.testing.expectEqual(99, cfg.bsp.max_queue_size);
    try std.testing.expectEqual(5_000, cfg.metric_reader.export_interval_ms);
}

test "a propagator list survives without the environment map" {
    var cfg = try resolveEnv(&.{.{ "OTEL_PROPAGATORS", "b3multi,jaeger,baggage" }}, null);
    defer cfg.deinit(allocator);
    var bundle = try config.propagatorBundleFromConfig(allocator, &cfg, null);
    defer bundle.deinit();
    try std.testing.expectEqual(3, bundle.members.len);
}

// ---- Failures while building a provider -----------------------------------

fn Building(comptime Provider: type) type {
    return struct {
        fn fromConfig(a: std.mem.Allocator, kind: config.ExporterKind) !void {
            const cfg: Config = .{
                .service_name = "checkout",
                .resource_attributes = "team=blue",
                .traces = .{ .exporter = kind, .sampler = .parentbased_traceidratio },
                .metrics = .{ .exporter = kind },
                .logs = .{ .exporter = kind },
            };
            var provider = try Provider.initFromConfig(a, &cfg);
            provider.deinit();
        }

        fn fromDefaults(a: std.mem.Allocator) !void {
            var provider = try Provider.init(a, .{});
            provider.deinit();
        }
    };
}

test "providers free everything when an allocation fails" {
    inline for (.{ TracerProvider, MeterProvider, LoggerProvider }) |Provider| {
        const building = Building(Provider);
        for ([_]config.ExporterKind{ .in_memory, .otlp_http, .none }) |kind| {
            try std.testing.checkAllAllocationFailures(allocator, building.fromConfig, .{kind});
        }
        try std.testing.checkAllAllocationFailures(allocator, building.fromDefaults, .{});
    }
}

// ---- Collectors that do not answer -----------------------------------------

test "OTEL_EXPORTER_OTLP_TIMEOUT ends an export to a silent collector" {
    if (build_options.otel_disabled or !build_options.use_devnw_tls or @import("builtin").single_threaded) return error.SkipZigTest;
    // The system completes the connection; nobody ever reads from it.
    var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io(), .{ .reuse_address = true });
    defer listener.deinit(io());
    var buf: [64]u8 = undefined;
    const endpoint = try std.fmt.bufPrint(&buf, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()});

    var cfg = try resolveEnv(&.{ .{ "OTEL_LOGS_EXPORTER", "otlp" }, .{ "OTEL_EXPORTER_OTLP_TIMEOUT", "200" } }, .{
        .logs = .{ .otlp = .{ .endpoint = endpoint, .allow_loopback = true } },
    });
    defer cfg.deinit(allocator);
    var lp = try LoggerProvider.initFromConfig(allocator, &cfg);
    defer lp.deinit();
    // Without a limit this never returns.
    lp.logger(.{ .name = "eng-8138" }).emit(.{ .severity = .info, .body = .{ .string = "work" } });
}
