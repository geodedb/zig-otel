// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// Resource — owned attribute set describing the entity producing
// telemetry. Built once at startup, merged from a stack of detectors,
// and shared by reference across the SDK.

const std = @import("std");
const builtin = @import("builtin");
const attrs = @import("../internal/attributes.zig");
const semconv = @import("../generated/semconv.zig");
const build_options = @import("build_options");
const environ_mod = @import("../internal/environ.zig");
const percent = @import("../propagation/percent.zig");

const log = std.log.scoped(.otel);

const EnvMap = std.process.Environ.Map;

pub const Resource = struct {
    attributes: attrs.AttributeSet,
    schema_url: []const u8 = "",
    /// Internal flag — true when this resource was assembled from one or
    /// more detectors. The SDK uses it to skip re-detection.
    detected: bool = false,

    pub fn init(allocator: std.mem.Allocator) Resource {
        return .{ .attributes = attrs.AttributeSet.init(allocator) };
    }

    pub fn deinit(self: *Resource) void {
        self.attributes.deinit();
    }

    /// Merge `other` into a copy of `self`. `other` wins on conflicts,
    /// matching the spec's "newer resource overrides older".
    pub fn merge(allocator: std.mem.Allocator, self: *const Resource, other: *const Resource) !Resource {
        var out = Resource.init(allocator);
        errdefer out.deinit();
        for (self.attributes.entries.items) |e| try out.attributes.put(e.key, e.value);
        for (other.attributes.entries.items) |e| try out.attributes.put(e.key, e.value);
        out.schema_url = if (other.schema_url.len != 0) other.schema_url else self.schema_url;
        out.detected = self.detected or other.detected;
        return out;
    }
};

pub const Detector = struct {
    ctx: ?*anyopaque,
    detectFn: *const fn (?*anyopaque, std.mem.Allocator) anyerror!Resource,

    pub fn detect(self: Detector, allocator: std.mem.Allocator) !Resource {
        return try self.detectFn(self.ctx, allocator);
    }
};

/// Default attribute set seeded by every otel SDK instance.
pub fn defaultResource(allocator: std.mem.Allocator) !Resource {
    var r = Resource.init(allocator);
    errdefer r.deinit();
    // Required by the specification for services that do not name themselves.
    try r.attributes.putString(semconv.service_name, "unknown_service");
    try r.attributes.putString(semconv.telemetry_sdk_name, "otel");
    try r.attributes.putString(semconv.telemetry_sdk_language, "zig");
    try r.attributes.putString(semconv.telemetry_sdk_version, build_options.version);
    return r;
}

/// `defaultResource` on the heap. Release with `deinit` and
/// `allocator.destroy`.
pub fn createDefault(allocator: std.mem.Allocator) !*Resource {
    const r = try allocator.create(Resource);
    errdefer allocator.destroy(r);
    r.* = try defaultResource(allocator);
    return r;
}

/// How a `key=value,key=value` list writes its keys and values.
pub const Encoding = enum {
    /// As in `OTEL_RESOURCE_ATTRIBUTES`; `%2C` stands for a comma.
    percent,
    /// As written, for lists from code. A value cannot contain a comma.
    literal,
};

/// The SDK defaults plus the attributes and service name from a resolved
/// `Config`. A non-empty `service_name` wins over a `service.name` in
/// `attributes`. The result owns copies of both. A malformed list is reported
/// and left out.
pub fn fromSettings(allocator: std.mem.Allocator, service_name: []const u8, attributes: []const u8, encoding: Encoding) !Resource {
    var r = try defaultResource(allocator);
    errdefer r.deinit();
    try putAttributes(&r, attributes, encoding);
    if (service_name.len > 0) try r.attributes.putString(semconv.service_name, service_name);
    return r;
}

/// `fromSettings` on the heap, for a provider that is moved after it is
/// built. Release with `deinit` and `allocator.destroy`.
pub fn createFromSettings(allocator: std.mem.Allocator, service_name: []const u8, attributes: []const u8, encoding: Encoding) !*Resource {
    const r = try allocator.create(Resource);
    errdefer allocator.destroy(r);
    r.* = try fromSettings(allocator, service_name, attributes, encoding);
    return r;
}

/// Combine a percent-encoded list with one from code, which wins for keys in
/// both. Returns a percent-encoded list owned by the caller.
pub fn mergeAttributes(allocator: std.mem.Allocator, configured: []const u8, code: []const u8, code_encoding: Encoding) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var merged: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    for (try decodePairs(a, configured, .percent)) |pair| try merged.put(a, pair.key, pair.value);
    for (try decodePairs(a, code, code_encoding)) |pair| try merged.put(a, pair.key, pair.value);

    var out: std.ArrayList(u8) = .empty;
    for (merged.keys(), merged.values(), 0..) |key, value, i| {
        if (i > 0) try out.append(a, ',');
        try percent.percentEncode(a, &out, key);
        try out.append(a, '=');
        try percent.percentEncode(a, &out, value);
    }
    return allocator.dupe(u8, out.items);
}

/// The value of `key` in a list, owned by the caller; null when absent.
pub fn findAttribute(allocator: std.mem.Allocator, attributes: []const u8, encoding: Encoding, key: []const u8) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var found: ?[]const u8 = null;
    for (try decodePairs(arena.allocator(), attributes, encoding)) |pair| {
        if (std.mem.eql(u8, pair.key, key)) found = pair.value;
    }
    return if (found) |value| try allocator.dupe(u8, value) else null;
}

/// False after reporting that `attributes` is malformed.
pub fn checkAttributes(allocator: std.mem.Allocator, attributes: []const u8, encoding: Encoding) !bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return try decodeOrReport(arena.allocator(), attributes, encoding) != null;
}

/// Reads `service.name` from `OTEL_SERVICE_NAME` and the resource attrs
/// list from `OTEL_RESOURCE_ATTRIBUTES`. Missing vars produce an empty
/// resource. Reads the live process environment; where that is not
/// possible (see `sdk.config.resolve`) detection returns
/// `error.EnvironmentUnavailable`, and `envMapDetector` is the alternative.
pub fn envDetector() Detector {
    return .{ .ctx = null, .detectFn = envDetect };
}

/// `envDetector` over an environment supplied by the caller. `env_map` must
/// outlive the returned detector.
pub fn envMapDetector(env_map: *const EnvMap) Detector {
    return .{ .ctx = @constCast(env_map), .detectFn = envMapDetect };
}

fn envDetect(_: ?*anyopaque, allocator: std.mem.Allocator) anyerror!Resource {
    var env_map = try environ_mod.capture(allocator);
    defer env_map.deinit();
    return resourceFromEnvMap(allocator, &env_map);
}

fn envMapDetect(ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror!Resource {
    const env_map: *const EnvMap = @ptrCast(@alignCast(ctx.?));
    return resourceFromEnvMap(allocator, env_map);
}

fn resourceFromEnvMap(allocator: std.mem.Allocator, env_map: *const EnvMap) !Resource {
    var r = Resource.init(allocator);
    errdefer r.deinit();
    if (environ_mod.lookup(env_map, "OTEL_RESOURCE_ATTRIBUTES")) |val| try putAttributes(&r, val, .percent);
    // Applied last: the spec gives OTEL_SERVICE_NAME precedence over a
    // service.name listed in OTEL_RESOURCE_ATTRIBUTES.
    if (environ_mod.lookup(env_map, "OTEL_SERVICE_NAME")) |val| try r.attributes.putString(semconv.service_name, val);
    return r;
}

fn putAttributes(r: *Resource, raw: []const u8, encoding: Encoding) !void {
    var arena = std.heap.ArenaAllocator.init(r.attributes.arena.child_allocator);
    defer arena.deinit();
    const pairs = try decodeOrReport(arena.allocator(), raw, encoding) orelse return;
    for (pairs) |pair| try r.attributes.putString(pair.key, pair.value);
}

const Pair = struct { key: []const u8, value: []const u8 };

/// Null after reporting an error in the list. As the specification asks, an
/// error in one pair discards the whole list.
fn decodeOrReport(arena: std.mem.Allocator, raw: []const u8, encoding: Encoding) error{OutOfMemory}!?[]const Pair {
    return decodePairs(arena, raw, encoding) catch |err| switch (err) {
        error.InvalidPercentEncoding, error.InvalidPair => {
            log.warn("ignoring all configured resource attributes: {t}", .{err});
            return null;
        },
        error.OutOfMemory => |e| return e,
    };
}

/// Read `key=value` pairs separated by commas.
fn decodePairs(
    arena: std.mem.Allocator,
    raw: []const u8,
    encoding: Encoding,
) error{ InvalidPercentEncoding, InvalidPair, OutOfMemory }![]const Pair {
    var pairs: std.ArrayList(Pair) = .empty;
    var iter = std.mem.splitScalar(u8, raw, ',');
    while (iter.next()) |pair_raw| {
        const pair = std.mem.trim(u8, pair_raw, " \t");
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return error.InvalidPair;
        const key = try decodeTrimmed(arena, pair[0..eq], encoding);
        if (key.len == 0) return error.InvalidPair;
        try pairs.append(arena, .{ .key = key, .value = try decodeTrimmed(arena, pair[eq + 1 ..], encoding) });
    }
    return pairs.items;
}

fn decodeTrimmed(
    arena: std.mem.Allocator,
    raw: []const u8,
    encoding: Encoding,
) error{ InvalidPercentEncoding, OutOfMemory }![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (encoding == .literal) return trimmed;
    var out: std.ArrayList(u8) = .empty;
    try percent.percentDecode(arena, &out, trimmed);
    return out.items;
}

pub fn processDetector() Detector {
    return .{ .ctx = null, .detectFn = processDetect };
}

fn processDetect(_: ?*anyopaque, allocator: std.mem.Allocator) anyerror!Resource {
    var r = Resource.init(allocator);
    errdefer r.deinit();
    if (processId()) |pid| try r.attributes.putInt(semconv.process_pid, pid);
    try r.attributes.putString(semconv.process_runtime_name, "zig");
    try r.attributes.putString(semconv.process_runtime_version, builtin.zig_version_string);
    return r;
}

/// Null where neither the OS nor libc offers a process id.
fn processId() ?i64 {
    return switch (builtin.os.tag) {
        .linux => std.os.linux.getpid(),
        .windows => std.os.windows.GetCurrentProcessId(),
        else => if (builtin.link_libc) std.c.getpid() else null,
    };
}

pub fn osDetector() Detector {
    return .{ .ctx = null, .detectFn = osDetect };
}

fn osDetect(_: ?*anyopaque, allocator: std.mem.Allocator) anyerror!Resource {
    var r = Resource.init(allocator);
    errdefer r.deinit();
    const tag = @tagName(builtin.os.tag);
    try r.attributes.putString(semconv.os_type, tag);
    return r;
}

pub fn hostDetector() Detector {
    return .{ .ctx = null, .detectFn = hostDetect };
}

fn hostDetect(_: ?*anyopaque, allocator: std.mem.Allocator) anyerror!Resource {
    var r = Resource.init(allocator);
    errdefer r.deinit();
    // std has no hostname lookup for Windows or WASI; host.name is omitted.
    if (comptime @TypeOf(std.posix.HOST_NAME_MAX) != void) {
        var hostname_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
        if (std.posix.gethostname(&hostname_buf)) |hostname| {
            try r.attributes.putString(semconv.host_name, hostname);
        } else |_| {}
    }
    const arch = @tagName(builtin.cpu.arch);
    try r.attributes.putString(semconv.host_arch, arch);
    return r;
}

/// Compose `detectors` into a single Resource, layering with the SDK
/// defaults. Detectors are applied in order; later detectors override
/// earlier ones on conflicts.
pub fn compose(allocator: std.mem.Allocator, detectors: []const Detector) !Resource {
    var current = try defaultResource(allocator);
    errdefer current.deinit();
    for (detectors) |d| {
        var detected = try d.detect(allocator);
        defer detected.deinit();
        var merged = try Resource.merge(allocator, &current, &detected);
        current.deinit();
        current = merged;
        merged = undefined;
    }
    current.detected = true;
    return current;
}

test "merge prefers the right-hand side" {
    var a = Resource.init(std.testing.allocator);
    defer a.deinit();
    try a.attributes.putString("service.name", "old");
    try a.attributes.putString("kept", "yes");

    var b = Resource.init(std.testing.allocator);
    defer b.deinit();
    try b.attributes.putString("service.name", "new");

    var merged = try Resource.merge(std.testing.allocator, &a, &b);
    defer merged.deinit();
    try std.testing.expectEqualStrings("new", merged.attributes.getString("service.name").?);
    try std.testing.expectEqualStrings("yes", merged.attributes.getString("kept").?);
}

test "default resource includes telemetry.sdk.* attrs" {
    var r = try defaultResource(std.testing.allocator);
    defer r.deinit();
    try std.testing.expectEqualStrings("otel", r.attributes.getString(semconv.telemetry_sdk_name).?);
    try std.testing.expectEqualStrings("zig", r.attributes.getString(semconv.telemetry_sdk_language).?);
}

test "parseResourceAttributes splits k=v pairs" {
    var r = Resource.init(std.testing.allocator);
    defer r.deinit();
    try putAttributes(&r, "service.namespace=demo, deployment.environment=prod", .percent);
    try std.testing.expectEqualStrings("demo", r.attributes.getString("service.namespace").?);
    try std.testing.expectEqualStrings("prod", r.attributes.getString("deployment.environment").?);
}
