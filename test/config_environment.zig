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
const builtin = @import("builtin");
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
    // The sequence `observability_init.Otel.init` runs in consumers. The
    // exporters are set here as well: were the environment not read, the
    // stdout default would write into the test runner's protocol and hang it.
    var cfg = try config.resolve(allocator, .{
        .traces = .{ .exporter = .in_memory },
        .metrics = .{ .exporter = .in_memory },
        .logs = .{ .exporter = .in_memory },
    });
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

test "empty variables count as unset" {
    var env_map = config.EnvMap.init(allocator);
    defer env_map.deinit();
    for ([_][]const u8{
        "OTEL_CONFIG_FILE",                    "OTEL_SDK_DISABLED",
        "OTEL_LOG_LEVEL",                      "OTEL_TRACES_SAMPLER",
        "OTEL_TRACES_SAMPLER_ARG",             "OTEL_TRACES_EXPORTER",
        "OTEL_METRICS_EXPORTER",               "OTEL_LOGS_EXPORTER",
        "OTEL_EXPORTER_OTLP_ENDPOINT",         "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT",
        "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT", "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT",
        "OTEL_EXPORTER_OTLP_PROTOCOL",         "OTEL_EXPORTER_OTLP_TIMEOUT",
        "OTEL_EXPORTER_OTLP_HEADERS",          "OTEL_SERVICE_NAME",
        "OTEL_RESOURCE_ATTRIBUTES",            "OTEL_PROPAGATORS",
        "OTEL_BSP_SCHEDULE_DELAY",             "OTEL_BSP_EXPORT_TIMEOUT",
        "OTEL_BSP_MAX_QUEUE_SIZE",             "OTEL_BSP_MAX_EXPORT_BATCH_SIZE",
        "OTEL_METRIC_EXPORT_INTERVAL",         "OTEL_METRIC_EXPORT_TIMEOUT",
    }) |name| try env_map.put(name, "");

    var cfg = try config.resolveWithEnvMap(allocator, null, &env_map);
    defer cfg.deinit(allocator);
    try std.testing.expectEqualDeep(config.Config{}, cfg);
}

test "an empty signal endpoint falls back to the general one" {
    var env_map = config.EnvMap.init(allocator);
    defer env_map.deinit();
    try env_map.put("OTEL_EXPORTER_OTLP_ENDPOINT", "http://collector.example.com:4318");
    try env_map.put("OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "");

    var cfg = try config.resolveWithEnvMap(allocator, null, &env_map);
    defer cfg.deinit(allocator);
    try std.testing.expectEqualStrings("http://collector.example.com:4318", cfg.traces.otlp.endpoint);
}

fn detectFrom(env_map: *config.EnvMap, service_name: []const u8, attributes: []const u8) !resource.Resource {
    try env_map.put("OTEL_SERVICE_NAME", service_name);
    try env_map.put("OTEL_RESOURCE_ATTRIBUTES", attributes);
    return resource.envMapDetector(env_map).detect(allocator);
}

test "an empty OTEL_SERVICE_NAME keeps service.name from the attributes" {
    var env_map = config.EnvMap.init(allocator);
    defer env_map.deinit();
    var r = try detectFrom(&env_map, "", "service.name=from-attributes");
    defer r.deinit();
    try std.testing.expectEqualStrings("from-attributes", r.attributes.getString("service.name").?);
}

test "resource attributes are percent-decoded" {
    var env_map = config.EnvMap.init(allocator);
    defer env_map.deinit();
    var r = try detectFrom(&env_map, "", "team=a%2Cb%3Dc, city = K%C3%B6ln ,,query=a=b");
    defer r.deinit();
    try std.testing.expectEqualStrings("a,b=c", r.attributes.getString("team").?);
    try std.testing.expectEqualStrings("K\u{f6}ln", r.attributes.getString("city").?);
    try std.testing.expectEqualStrings("a=b", r.attributes.getString("query").?);
}

test "malformed resource attributes are discarded as a whole" {
    for ([_][]const u8{ "good=1,bad=50%zz", "good=1,bad=5%2", "good=1,bad", "good=1,=bad" }) |attributes| {
        var env_map = config.EnvMap.init(allocator);
        defer env_map.deinit();
        var r = try detectFrom(&env_map, "still-applied", attributes);
        defer r.deinit();
        try std.testing.expect(r.attributes.getString("good") == null);
        try std.testing.expectEqualStrings("still-applied", r.attributes.getString("service.name").?);
    }
}

test "OTEL_CONFIG_FILE may be exactly as large as the documented limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const content = try allocator.alloc(u8, config.max_config_file_bytes + 1);
    defer allocator.free(content);
    @memset(content, '\n');
    const setting = "disabled: true\n";
    @memcpy(content[0..setting.len], setting);

    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/otel.yaml", .{&tmp.sub_path});
    defer allocator.free(path);
    var env_map = config.EnvMap.init(allocator);
    defer env_map.deinit();
    try env_map.put("OTEL_CONFIG_FILE", path);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "otel.yaml", .data = content[0..config.max_config_file_bytes] });
    var cfg = try config.resolveWithEnvMap(allocator, null, &env_map);
    defer cfg.deinit(allocator);
    try std.testing.expect(cfg.disabled);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "otel.yaml", .data = content });
    try std.testing.expectError(error.StreamTooLong, config.resolveWithEnvMap(allocator, null, &env_map));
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

    const pid: ?i64 = switch (builtin.os.tag) {
        .linux => std.os.linux.getpid(),
        .windows => std.os.windows.GetCurrentProcessId(),
        else => if (builtin.link_libc) std.c.getpid() else null,
    };
    const expected = pid orelse return;
    for (r.attributes.entries.items) |entry| {
        if (std.mem.eql(u8, entry.key, "process.pid")) return std.testing.expectEqual(expected, entry.value.int);
    }
    return error.TestExpectedProcessId;
}
