// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// ENG-8138: which layer wins when code, YAML and the environment set the
// same thing, and what happens to resource attributes on the way.

const std = @import("std");
const otel = @import("otel");
const build_options = @import("build_options");

const allocator = std.testing.allocator;
const config = otel.sdk.config;
const Config = config.Config;
const TracerProvider = otel.sdk.trace.TracerProvider;

const Var = struct { []const u8, []const u8 };

fn resolveEnv(vars: []const Var, overrides: ?Config) !Config {
    var env_map = config.EnvMap.init(allocator);
    defer env_map.deinit();
    for (vars) |v| try env_map.put(v[0], v[1]);
    return config.resolveWithEnvMap(allocator, overrides, &env_map);
}

/// The resource a provider built from these settings exports.
fn expectResource(vars: []const Var, overrides: ?Config, expected: []const Var) !void {
    var cfg = try resolveEnv(vars, overrides);
    defer cfg.deinit(allocator);
    cfg.traces.exporter = .none;
    var tp = try TracerProvider.initFromConfig(allocator, &cfg);
    defer tp.deinit();
    for (expected) |e| {
        errdefer std.debug.print("attribute {s}\n", .{e[0]});
        try std.testing.expectEqualStrings(e[1], tp.resource.attributes.getString(e[0]) orelse "(missing)");
    }
}

test "values marked explicit win even when they equal the default" {
    const vars = [_]Var{
        .{ "OTEL_SDK_DISABLED", "true" },
        .{ "OTEL_TRACES_SAMPLER", "always_off" },
        .{ "OTEL_TRACES_SAMPLER_ARG", "0.5" },
        .{ "OTEL_TRACES_EXPORTER", "otlp" },
        .{ "OTEL_METRICS_EXPORTER", "otlp" },
        .{ "OTEL_LOGS_EXPORTER", "none" },
        .{ "OTEL_EXPORTER_OTLP_ENDPOINT", "http://env.example.com:4318" },
        .{ "OTEL_EXPORTER_OTLP_HEADERS", "a=b" },
        .{ "OTEL_EXPORTER_OTLP_TIMEOUT", "5" },
        .{ "OTEL_BSP_MAX_QUEUE_SIZE", "7" },
        .{ "OTEL_METRIC_EXPORT_INTERVAL", "1500" },
    };
    var from_env = try resolveEnv(&vars, .{});
    defer from_env.deinit(allocator);
    try std.testing.expect(from_env.disabled);
    try std.testing.expectEqual(.always_off, from_env.traces.sampler);

    var cfg = try resolveEnv(&vars, .{ .explicit = .initMany(&.{
        .disabled,         .sampler,            .sampler_arg,            .traces_exporter,
        .metrics_exporter, .logs_exporter,      .traces_endpoint,        .traces_headers,
        .traces_timeout,   .bsp_max_queue_size, .metric_export_interval,
    }) });
    defer cfg.deinit(allocator);
    const defaults: Config = .{};
    try std.testing.expect(!cfg.disabled);
    try std.testing.expectEqual(.always_on, cfg.traces.sampler);
    try std.testing.expectEqual(1.0, cfg.traces.sampler_arg);
    try std.testing.expectEqual(.stdout, cfg.traces.exporter);
    try std.testing.expectEqual(.stdout, cfg.metrics.exporter);
    try std.testing.expect(cfg.metrics.exporterChosen());
    try std.testing.expectEqual(.stdout, cfg.logs.exporter);
    try std.testing.expectEqualStrings(defaults.traces.otlp.endpoint, cfg.traces.otlp.endpoint);
    try std.testing.expectEqual(null, cfg.traces.otlp.headers);
    try std.testing.expectEqual(defaults.traces.otlp.timeout_ms, cfg.traces.otlp.timeout_ms);
    try std.testing.expectEqual(defaults.bsp.max_queue_size, cfg.bsp.max_queue_size);
    try std.testing.expectEqual(60_000, cfg.effectiveMetricReader().export_interval_ms);
    // Not marked, so the environment still applies.
    try std.testing.expectEqualStrings("http://env.example.com:4318", cfg.logs.otlp.endpoint);
}

test "values marked explicit survive resolving again" {
    const vars = [_]Var{
        .{ "OTEL_TRACES_SAMPLER", "always_off" },
        .{ "OTEL_EXPORTER_OTLP_TIMEOUT", "5" },
        .{ "OTEL_METRICS_EXPORTER", "none" },
    };
    var first = try resolveEnv(&vars, .{ .explicit = .initMany(&.{ .sampler, .traces_timeout }) });
    defer first.deinit(allocator);
    var second = try resolveEnv(&vars, first);
    defer second.deinit(allocator);
    try std.testing.expectEqual(.always_on, second.traces.sampler);
    try std.testing.expectEqual(first.traces.otlp.timeout_ms, second.traces.otlp.timeout_ms);
    try std.testing.expectEqual(.none, second.metrics.exporter);
}

test "an interval equal to the default is not replaced by the older field" {
    var cfg = try resolveEnv(&.{.{ "OTEL_METRIC_EXPORT_INTERVAL", "60000" }}, null);
    defer cfg.deinit(allocator);
    cfg.metrics.interval_ms = 1_500;
    try std.testing.expectEqual(60_000, cfg.effectiveMetricReader().export_interval_ms);
}

test "attributes from code are merged by key and taken literally" {
    const vars = [_]Var{.{ "OTEL_RESOURCE_ATTRIBUTES", "team=a%2Cb,region=eu,load=5%25" }};
    try expectResource(&vars, .{ .resource_attributes = "region=us,share=50%,path=a%2Fb" }, &.{
        .{ "team", "a,b" },
        .{ "load", "5%" },
        .{ "region", "us" },
        .{ "share", "50%" },
        .{ "path", "a%2Fb" },
    });
}

test "a resolved config can be passed to resolve again" {
    var first = try resolveEnv(&.{}, .{ .resource_attributes = "share=50%", .service_name = "checkout" });
    defer first.deinit(allocator);
    try expectResource(&.{}, first, &.{ .{ "share", "50%" }, .{ "service.name", "checkout" } });
}

test "a config built by hand takes its attributes literally" {
    const cfg: Config = .{ .resource_attributes = "share=50%", .traces = .{ .exporter = .none } };
    var tp = try TracerProvider.initFromConfig(allocator, &cfg);
    defer tp.deinit();
    try std.testing.expectEqualStrings("50%", tp.resource.attributes.getString("share").?);
}

test "service.name follows code, then OTEL_SERVICE_NAME, then the attributes" {
    const name: Var = .{ "OTEL_SERVICE_NAME", "env-name" };
    const attribute: Var = .{ "OTEL_RESOURCE_ATTRIBUTES", "service.name=env-attribute" };
    const cases = [_]struct { vars: []const Var, code: Config, expected: []const u8 }{
        .{ .vars = &.{ name, attribute }, .code = .{ .service_name = "code", .resource_attributes = "service.name=code-attribute" }, .expected = "code" },
        .{ .vars = &.{ name, attribute }, .code = .{ .resource_attributes = "service.name=code-attribute" }, .expected = "code-attribute" },
        .{ .vars = &.{ name, attribute }, .code = .{}, .expected = "env-name" },
        .{ .vars = &.{attribute}, .code = .{}, .expected = "env-attribute" },
        // Required by the specification when nothing names the service.
        .{ .vars = &.{}, .code = .{}, .expected = "unknown_service" },
    };
    for (cases) |case| try expectResource(case.vars, case.code, &.{.{ "service.name", case.expected }});
}

test "resolve leaves the service name empty when nothing sets it" {
    // Callers test for this to supply a default of their own.
    var cfg = try resolveEnv(&.{}, null);
    defer cfg.deinit(allocator);
    try std.testing.expectEqualStrings("", cfg.service_name);
}

test "malformed attributes are removed by resolve, not reported again by each provider" {
    var cfg = try resolveEnv(&.{.{ "OTEL_RESOURCE_ATTRIBUTES", "good=1,bad=50%zz" }}, null);
    defer cfg.deinit(allocator);
    try std.testing.expectEqualStrings("", cfg.resource_attributes);
}

const YamlLoader = *const fn (*Config, std.mem.Allocator, []const u8) anyerror!void;

fn inRepoYaml(cfg: *Config, a: std.mem.Allocator, source: []const u8) anyerror!void {
    return config.applyYamlString(cfg, a, source);
}

fn devnwYaml(cfg: *Config, a: std.mem.Allocator, source: []const u8) anyerror!void {
    return config.applyYamlStringDevnw(cfg, a, source);
}

const yaml_loaders = [_]YamlLoader{ inRepoYaml, devnwYaml };

test "sampler_arg in YAML may be quoted and must be a number" {
    for (yaml_loaders[0..if (build_options.use_devnw_config) 2 else 1]) |load| {
        for ([_][]const u8{ "0.25", "\"0.25\"", "'0.25'" }) |value| {
            const source = try std.fmt.allocPrint(allocator, "traces:\n  sampler_arg: {s}\n", .{value});
            defer allocator.free(source);
            var cfg: Config = .{};
            defer cfg.deinit(allocator);
            try load(&cfg, allocator, source);
            try std.testing.expectEqual(0.25, cfg.traces.sampler_arg);
        }
        for ([_][]const u8{ "", "~", "null" }) |value| {
            const source = try std.fmt.allocPrint(allocator, "traces:\n  sampler_arg: {s}\n", .{value});
            defer allocator.free(source);
            var cfg: Config = .{ .traces = .{ .sampler_arg = 0.75 } };
            defer cfg.deinit(allocator);
            try load(&cfg, allocator, source);
            try std.testing.expectEqual(0.75, cfg.traces.sampler_arg);
        }
        for ([_][]const u8{ "often", "\"often\"", "\"\"", "\"null\"", "'~'", "true" }) |value| {
            const source = try std.fmt.allocPrint(allocator, "traces:\n  sampler_arg: {s}\n", .{value});
            defer allocator.free(source);
            var cfg: Config = .{};
            defer cfg.deinit(allocator);
            try std.testing.expectError(error.InvalidConfig, load(&cfg, allocator, source));
        }
    }
}
