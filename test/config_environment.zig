// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// ENG-8119: the entry points that read the live process environment.
//
// `build.zig` runs this file twice, with and without libc, because each
// variant finds the environment in a different place. It sets the OTEL_*
// variables asserted below on the test process. Exporters are in-memory, so
// nothing leaves the process.

const std = @import("std");
const otel = @import("otel");

const allocator = std.testing.allocator;
const config = otel.sdk.config;
const resource = otel.sdk.resource;

test "resolve reads the process environment and OTEL_CONFIG_FILE" {
    var cfg = try config.resolve(allocator, null);
    defer cfg.deinit(allocator);

    try std.testing.expectEqualStrings("eng-8119-service", cfg.service_name);
    try std.testing.expectEqual(config.ExporterKind.in_memory, cfg.traces.exporter);
    try std.testing.expectEqualStrings("http://env-collector.example.com:4318", cfg.metrics.otlp.endpoint);
    // The YAML file overrides the environment for the signal it names.
    try std.testing.expectEqualStrings("http://yaml-collector.example.com:4318", cfg.traces.otlp.endpoint);
}

test "resolve applies caller overrides over the environment" {
    var cfg = try config.resolve(allocator, .{ .service_name = "from-code" });
    defer cfg.deinit(allocator);
    try std.testing.expectEqualStrings("from-code", cfg.service_name);
}

test "resolved config builds all three providers" {
    // The sequence `observability_init.Otel.init` runs in consumers.
    var cfg = try config.resolve(allocator, null);
    defer cfg.deinit(allocator);

    var tp = try otel.sdk.trace.TracerProvider.initFromConfig(allocator, &cfg);
    defer tp.deinit();
    var mp = try otel.sdk.metrics.MeterProvider.initFromConfig(allocator, &cfg);
    defer mp.deinit();
    var lp = try otel.sdk.logs.LoggerProvider.initFromConfig(allocator, &cfg);
    defer lp.deinit();

    var span = try tp.tracer(.{ .name = "eng-8119" }).startSpan(.empty(), "work", .{});
    span.end(null);
    try tp.forceFlush(2_000);
}

test "resolveWithEnvMap uses only the given map" {
    var env_map = config.EnvMap.init(allocator);
    defer env_map.deinit();
    try env_map.put("OTEL_SERVICE_NAME", "from-map");

    var cfg = try config.resolveWithEnvMap(allocator, null, &env_map);
    defer cfg.deinit(allocator);
    try std.testing.expectEqualStrings("from-map", cfg.service_name);
    try std.testing.expectEqual(config.ExporterKind.stdout, cfg.traces.exporter);
}

test "resolveWithEnvMap reports an unreadable OTEL_CONFIG_FILE" {
    var env_map = config.EnvMap.init(allocator);
    defer env_map.deinit();
    try env_map.put("OTEL_CONFIG_FILE", "test/fixtures/does-not-exist.yaml");
    try std.testing.expectError(error.FileNotFound, config.resolveWithEnvMap(allocator, null, &env_map));
}

test "envDetector reads the process environment" {
    var r = try resource.envDetector().detect(allocator);
    defer r.deinit();
    // OTEL_SERVICE_NAME wins over service.name in OTEL_RESOURCE_ATTRIBUTES.
    try std.testing.expectEqualStrings("eng-8119-service", r.attributes.getString("service.name").?);
    try std.testing.expectEqualStrings("test", r.attributes.getString("deployment.environment").?);
}

test "envMapDetector uses only the given map" {
    var env_map = config.EnvMap.init(allocator);
    defer env_map.deinit();
    try env_map.put("OTEL_RESOURCE_ATTRIBUTES", "service.name=from-map");

    var r = try resource.envMapDetector(&env_map).detect(allocator);
    defer r.deinit();
    try std.testing.expectEqualStrings("from-map", r.attributes.getString("service.name").?);
    try std.testing.expect(r.attributes.getString("deployment.environment") == null);
}

test "compose runs every built-in detector" {
    var r = try resource.compose(allocator, &.{
        resource.envDetector(),
        resource.processDetector(),
        resource.osDetector(),
        resource.hostDetector(),
    });
    defer r.deinit();
    try std.testing.expectEqualStrings("eng-8119-service", r.attributes.getString("service.name").?);
    try std.testing.expect(r.attributes.getString("host.arch") != null);
}
