// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// Configuration plumbing — environment variables, declarative YAML, and
// precedence resolution. The precedence rule, top-down: code overrides
// declarative, declarative overrides environment, environment overrides
// defaults. Failures fail closed (return error) so misconfigurations
// never silently degrade telemetry.

const std = @import("std");
const build_options = @import("build_options");
const devnw_yaml = if (build_options.use_devnw_config) @import("yaml") else struct {};
const propagator_mod = @import("../propagation/propagator.zig");
const b3_propagator = @import("../propagation/b3.zig");
const jaeger_propagator = @import("../propagation/jaeger.zig");
const resource_mod = @import("resource.zig");
const semconv = @import("../generated/semconv.zig");
const environ_mod = @import("../internal/environ.zig");
const sync = @import("../internal/sync.zig");

const log = std.log.scoped(.otel);

/// Largest `OTEL_CONFIG_FILE` accepted, in bytes.
pub const max_config_file_bytes: usize = 1 << 20;

pub const ExporterKind = enum {
    in_memory,
    stdout,
    file,
    otlp_http,
    otlp_grpc,
    prometheus,
    none,

    pub fn fromString(s: []const u8) ExporterKind {
        if (std.ascii.eqlIgnoreCase(s, "in_memory") or std.ascii.eqlIgnoreCase(s, "memory")) return .in_memory;
        if (std.ascii.eqlIgnoreCase(s, "console") or std.ascii.eqlIgnoreCase(s, "stdout")) return .stdout;
        if (std.ascii.eqlIgnoreCase(s, "file")) return .file;
        if (std.ascii.eqlIgnoreCase(s, "otlp") or std.ascii.eqlIgnoreCase(s, "otlp_http")) return .otlp_http;
        if (std.ascii.eqlIgnoreCase(s, "otlp_grpc")) return .otlp_grpc;
        if (std.ascii.eqlIgnoreCase(s, "prometheus")) return .prometheus;
        return .none;
    }
};

pub const Protocol = enum {
    http_protobuf,
    http_json,
    grpc,

    pub fn fromString(s: []const u8) ?Protocol {
        if (std.ascii.eqlIgnoreCase(s, "http/protobuf") or std.ascii.eqlIgnoreCase(s, "http_protobuf")) return .http_protobuf;
        if (std.ascii.eqlIgnoreCase(s, "http/json") or std.ascii.eqlIgnoreCase(s, "http_json")) return .http_json;
        if (std.ascii.eqlIgnoreCase(s, "grpc")) return .grpc;
        return null;
    }
};

pub const OtlpConfig = struct {
    endpoint: []const u8 = "http://localhost:4318",
    protocol: Protocol = .http_protobuf,
    headers: ?[]const u8 = null,
    timeout_ms: u64 = 10_000,
    compression: enum { none, gzip } = .none,
    insecure: bool = false,
    // GAP-SEC-H-4: removed `skip_tls_verify` field. Zig 0.16
    // `std.http.Client` doesn't expose a stable per-fetch TLS-verify
    // knob, so the field used to be silently ignored — a known
    // foot-gun. TLS verification is therefore always on for the HTTPS
    // path. If a future Zig release stabilises the API, plumb it
    // through then; until then refusing to ship the field forces
    // operators to use the documented escape hatch (set the OS-level
    // SSL_CERT_FILE during dev) rather than a flag they think works.
    /// Opt-in: allow loopback addresses (127.0.0.0/8, ::1, "localhost") in
    /// the endpoint. Off by default to discourage accidentally exporting
    /// telemetry to a developer-only collector in production. The default
    /// `http://localhost:4318` is grandfathered in `Config.validate` since
    /// it's the OTel-spec default; callers who set a *different* loopback
    /// endpoint must opt in.
    allow_loopback: bool = false,
    /// Internal: marks endpoint as allocator-owned (set by env/YAML loaders
    /// after duping). Defaults remain static literals.
    endpoint_owned: bool = false,
    /// Internal: marks headers as allocator-owned.
    headers_owned: bool = false,
};

/// Maximum permitted OTLP timeout. The spec doesn't mandate a ceiling,
/// but a runaway value (e.g. u64 max read out of YAML) would block the
/// exporter forever. 10 minutes is well above any sane upper bound.
pub const max_otlp_timeout_ms: u64 = 600_000;

/// Validate an OTLP endpoint URL.
///
/// Rejects (returning `error.InvalidEndpoint`):
///   - Empty strings
///   - Non-`http`/`https` schemes (no `file://`, `gopher://`, etc.)
///   - Link-local IPv4 (169.254.0.0/16) — covers the AWS/GCP/Azure
///     instance-metadata SSRF target 169.254.169.254
///   - Link-local IPv6 (fe80::/10)
///   - IPv4-mapped IPv6 link-local (`[::ffff:169.254.x.x]`)
///   - Loopback hosts (127.0.0.0/8, ::1, "localhost") UNLESS
///     `allow_loopback` is true. The default endpoint
///     `http://localhost:4318` is grandfathered: callers don't have to
///     opt-in for the OTel-spec default, only for *user-supplied*
///     loopback endpoints.
/// Spec-default OTLP endpoints that are grandfathered past the loopback
/// opt-in. A caller who never sets an endpoint (or who uses the OTLP/gRPC
/// standard `localhost:4317`) must not be forced to opt into loopback for
/// the zero-config local-collector case. Link-local / instance-metadata
/// hosts are still rejected — grandfathering only waives the loopback
/// opt-in, never the SSRF blocklist.
pub fn isSpecDefaultEndpoint(endpoint: []const u8) bool {
    return std.mem.eql(u8, endpoint, "http://localhost:4318") or
        std.mem.eql(u8, endpoint, "http://localhost:4317") or
        std.mem.eql(u8, endpoint, "localhost:4317");
}

pub fn validateEndpoint(endpoint: []const u8, allow_loopback: bool) !void {
    if (endpoint.len == 0) return error.InvalidEndpoint;

    // Grandfather the default — many callers never set an endpoint at all
    // and the spec defines this as the localhost fallback.
    if (isSpecDefaultEndpoint(endpoint)) return;

    // Scheme must be http:// or https://, case-insensitive.
    var rest: []const u8 = endpoint;
    if (std.ascii.startsWithIgnoreCase(endpoint, "https://")) {
        rest = endpoint["https://".len..];
    } else if (std.ascii.startsWithIgnoreCase(endpoint, "http://")) {
        rest = endpoint["http://".len..];
    } else {
        return error.InvalidEndpoint;
    }

    // Authority = everything up to the first '/' (path), '?' (query) or '#'.
    if (rest.len == 0) return error.InvalidEndpoint;
    var authority = rest;
    for (rest, 0..) |c, i| {
        if (c == '/' or c == '?' or c == '#') {
            authority = rest[0..i];
            break;
        }
    }

    // Strip userinfo. The authority is `[userinfo@]host[:port]`; userinfo
    // may itself contain ':' (user:pass), so it MUST be removed before the
    // host/port split — otherwise `http://user:pass@169.254.169.254/` would
    // mis-parse the host as `user` and slip past the SSRF guard while the
    // real connection (per std.Uri) targets the post-`@` host. Split on the
    // LAST '@' so an '@' inside userinfo doesn't confuse the host.
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        authority = authority[at + 1 ..];
    }
    if (authority.len == 0) return error.InvalidEndpoint;

    // Host vs port. Bracketed IPv6 hosts are special-cased so the colon
    // inside the address isn't treated as a port separator.
    var host: []const u8 = undefined;
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidEndpoint;
        host = authority[1..close];
    } else {
        const colon = std.mem.indexOfScalar(u8, authority, ':');
        host = if (colon) |c| authority[0..c] else authority;
    }

    return validateHost(host, allow_loopback);
}

/// Canonicalize an IPv4 literal in any of the `inet_aton(3)` forms the OS
/// resolver accepts — dotted-quad, 1/2/3-part dotted, and bare decimal /
/// hex (`0x`) / octal (`0`) integers — into its 4 address bytes. Returns
/// `null` if `host` is not an integer IPv4 literal (e.g. a DNS name).
/// This is what makes the SSRF guard robust against `http://2852039166/`
/// (decimal 169.254.169.254) and `http://0xA9FEA9FE/`.
fn canonicalizeIpv4(host: []const u8) ?[4]u8 {
    if (host.len == 0) return null;
    var parts: [4]u32 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, host, '.');
    while (it.next()) |part| {
        if (n >= 4) return null; // > 4 parts is not a valid literal
        const v = parseIntAuto(part) orelse return null;
        parts[n] = v;
        n += 1;
    }
    if (n == 0) return null;
    var addr: u32 = undefined;
    switch (n) {
        // a            -> 32-bit value
        1 => addr = parts[0],
        // a.b          -> a(8) . b(24)
        2 => {
            if (parts[0] > 0xff or parts[1] > 0xff_ffff) return null;
            addr = (parts[0] << 24) | parts[1];
        },
        // a.b.c        -> a(8) . b(8) . c(16)
        3 => {
            if (parts[0] > 0xff or parts[1] > 0xff or parts[2] > 0xffff) return null;
            addr = (parts[0] << 24) | (parts[1] << 16) | parts[2];
        },
        // a.b.c.d
        4 => {
            if (parts[0] > 0xff or parts[1] > 0xff or parts[2] > 0xff or parts[3] > 0xff) return null;
            addr = (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3];
        },
        else => return null,
    }
    return .{
        @truncate(addr >> 24),
        @truncate(addr >> 16),
        @truncate(addr >> 8),
        @truncate(addr),
    };
}

/// Parse one IPv4 segment in decimal / hex (`0x`) / octal (`0`) form, as
/// `inet_aton` does. Returns null on any malformed input (so a DNS label
/// like `evil` yields null and the host is treated as a name).
fn parseIntAuto(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    // `std.fmt.parseInt` accepts Zig integer syntax (leading sign, `_` digit
    // separators) that `inet_aton` does not. Reject those so the guard's
    // canonicalization mirrors the resolver exactly (QN3-3).
    for (s) |c| if (c == '_' or c == '+' or c == '-') return null;
    if (s.len >= 2 and (s[1] == 'x' or s[1] == 'X') and s[0] == '0') {
        return std.fmt.parseInt(u32, s[2..], 16) catch null;
    }
    if (s.len >= 2 and s[0] == '0') {
        return std.fmt.parseInt(u32, s[1..], 8) catch null;
    }
    return std.fmt.parseInt(u32, s, 10) catch null;
}

/// True if `v4` is in a blocked range: link-local 169.254.0.0/16 (the cloud
/// instance-metadata target) always; loopback 127.0.0.0/8 unless opted in.
fn ipv4Blocked(v4: [4]u8, allow_loopback: bool) bool {
    if (v4[0] == 169 and v4[1] == 254) return true; // 169.254.0.0/16
    if (!allow_loopback and v4[0] == 127) return true; // 127.0.0.0/8
    return false;
}

/// Extract the embedded IPv4 from an IPv4-mapped/compatible IPv6 literal
/// written with a `::ffff:` (or bare `::`) prefix, where the embedded
/// address may be dotted (`::ffff:169.254.169.254`) OR two hex groups
/// (`::ffff:a9fe:a9fe`). Zig's own `parseIp6` rejects the hex-group form,
/// but `getaddrinfo` (used by some transports, e.g. grpc-zig) accepts it —
/// so we canonicalize it ourselves to keep the SSRF guard transport-agnostic.
/// Returns null when `host_lc` is not such a literal.
fn mappedEmbeddedIpv4(host_lc: []const u8) ?[4]u8 {
    var tail: []const u8 = undefined;
    if (std.mem.startsWith(u8, host_lc, "::ffff:")) {
        tail = host_lc["::ffff:".len..];
    } else if (std.mem.startsWith(u8, host_lc, "::") and host_lc.len > 2) {
        tail = host_lc[2..];
    } else return null;
    if (tail.len == 0) return null;

    // Dotted embedded form.
    if (std.mem.indexOfScalar(u8, tail, '.') != null) return canonicalizeIpv4(tail);

    // Two 16-bit hex groups: `HHHH:HHHH`.
    if (std.mem.indexOfScalar(u8, tail, ':')) |colon| {
        const hi = std.fmt.parseInt(u16, tail[0..colon], 16) catch return null;
        const lo = std.fmt.parseInt(u16, tail[colon + 1 ..], 16) catch return null;
        return .{ @truncate(hi >> 8), @truncate(hi), @truncate(lo >> 8), @truncate(lo) };
    }
    return null;
}

/// Validate a bare host (no scheme, no port, no brackets) against the
/// same link-local / loopback / instance-metadata blocklist that
/// `validateEndpoint` applies. Split out so transports that store the
/// endpoint without an `http(s)://` scheme — e.g. the OTLP/gRPC exporter,
/// whose endpoint form is `host:port` — can apply the SSRF guard against
/// their already-parsed host without re-deriving a URL.
///
/// AS-1: enforced at exporter construction (`OtlpHttpExporter.init` /
/// `OtlpGrpcExporter.init`), not just inside `Config.validate()`. The
/// factory / `initFromConfig` / direct-construction paths previously
/// bypassed the guard, letting an attacker-controlled endpoint reach the
/// cloud instance-metadata service (169.254.169.254).
pub fn validateHost(host_in: []const u8, allow_loopback: bool) !void {
    if (host_in.len == 0) return error.InvalidEndpoint;

    // Defense-in-depth: strip any userinfo the caller failed to remove, so
    // we always validate the host the OS resolver will actually dial.
    var host = host_in;
    if (std.mem.lastIndexOfScalar(u8, host, '@')) |at| host = host[at + 1 ..];
    if (host.len == 0) return error.InvalidEndpoint;

    // Normalise host: lowercase ASCII into a bounded buffer.
    var host_buf: [256]u8 = undefined;
    if (host.len > host_buf.len) return error.InvalidEndpoint;
    for (host, 0..) |c, i| host_buf[i] = std.ascii.toLower(c);
    const host_lc = host_buf[0..host.len];

    // --- IPv4 literals (incl. decimal/hex/octal/short-form via inet_aton) ---
    // Canonicalize to bytes BEFORE range-checking so `2852039166`,
    // `0xA9FEA9FE`, `0251.0376.0251.0376`, and `169.254.169.254` all map to
    // the same address and are blocked uniformly (CWE-918 canonicalization).
    if (canonicalizeIpv4(host_lc)) |v4| {
        if (ipv4Blocked(v4, allow_loopback)) return error.InvalidEndpoint;
        return; // a well-formed, non-blocked IPv4 literal — accept
    }

    // --- IPv4-mapped/compatible IPv6, incl. the hex-group form Zig's own
    // parser rejects but getaddrinfo accepts (transport-agnostic guard). ---
    if (mappedEmbeddedIpv4(host_lc)) |v4| {
        if (ipv4Blocked(v4, allow_loopback)) return error.InvalidEndpoint;
        // A non-blocked mapped form in hex-group notation (e.g. ::ffff:0102:0304)
        // intentionally falls through: parseIp6 rejects the hex-group form, so it
        // reaches the DNS fallback and is accepted (correct — not a blocked
        // address). The dotted form (::ffff:1.2.3.4) is instead accepted by the
        // IPv6 block below, after its mapped/compat range-check. (QN3-4)
    }

    // --- IPv6 literals (parse, then range-check on the address bytes) ---
    if (std.Io.net.IpAddress.parseIp6(host_lc, 0)) |addr6| {
        const b: [16]u8 = addr6.ip6.bytes;
        // IPv4-mapped (::ffff:a.b.c.d) and IPv4-compatible (::a.b.c.d):
        // check the embedded IPv4 against the v4 blocklist so the hex form
        // `::ffff:a9fe:a9fe` is caught, not just the dotted `::ffff:169.254.`.
        const mapped = std.mem.eql(u8, b[0..10], &[_]u8{0} ** 10) and b[10] == 0xff and b[11] == 0xff;
        const compat = std.mem.eql(u8, b[0..12], &[_]u8{0} ** 12) and !(b[12] == 0 and b[13] == 0 and b[14] == 0 and (b[15] == 0 or b[15] == 1));
        if (mapped or compat) {
            if (ipv4Blocked(.{ b[12], b[13], b[14], b[15] }, allow_loopback)) return error.InvalidEndpoint;
        }
        // Link-local fe80::/10 (first 10 bits = 1111111010).
        if (b[0] == 0xfe and (b[1] & 0xc0) == 0x80) return error.InvalidEndpoint;
        // Loopback ::1.
        if (!allow_loopback and std.mem.eql(u8, &b, &([_]u8{0} ** 15 ++ [_]u8{1}))) return error.InvalidEndpoint;
        return;
    } else |_| {}

    // --- DNS name fallback (not an IP literal) ---
    // `localhost` (and any name) reaches here. Block the loopback name unless
    // opted in; other names are accepted (DNS-rebinding is out of scope of a
    // static endpoint guard).
    if (!allow_loopback and std.mem.eql(u8, host_lc, "localhost")) return error.InvalidEndpoint;
}

/// Built-in samplers selectable by name. A parent-based sampler follows the
/// parent span's decision and asks its root sampler only for root spans.
pub const SamplerKind = enum {
    always_on,
    always_off,
    /// Parent-based with an `always_on` root (`parentbased_always_on`).
    parent_based,
    traceidratio,
    parentbased_always_off,
    parentbased_traceidratio,

    /// Accepts the `OTEL_TRACES_SAMPLER` names and `parent_based`, in any
    /// case. Returns null for names this SDK does not implement.
    pub fn fromString(s: []const u8) ?SamplerKind {
        if (std.ascii.eqlIgnoreCase(s, "parentbased_always_on")) return .parent_based;
        inline for (@typeInfo(SamplerKind).@"enum".fields) |field| {
            if (std.ascii.eqlIgnoreCase(s, field.name)) return @enumFromInt(field.value);
        }
        return null;
    }
};

pub const TraceProviderConfig = struct {
    /// The specification's default is `parentbased_always_on`; this SDK has
    /// always sampled everything unless told otherwise and keeps doing so.
    sampler: SamplerKind = .always_on,
    /// Sampling ratio in 0..1, read by the two ratio samplers only.
    sampler_arg: f64 = 1.0,
    exporter: ExporterKind = .stdout,
    otlp: OtlpConfig = .{},
};

pub const MetricProviderConfig = struct {
    exporter: ExporterKind = .stdout,
    /// Set when the environment or YAML named the exporter.
    /// `MeterProvider.initFromConfig` exports periodically only when an
    /// exporter was chosen, so a program that configures nothing does not
    /// start writing metrics to stdout. In code, any kind other than
    /// `.stdout` counts as chosen; set this flag to choose `.stdout`.
    exporter_configured: bool = false,
    /// Older name for `Config.metric_reader.export_interval_ms`, used only
    /// while that one is not configured.
    interval_ms: u64 = default_export_interval_ms,
    otlp: OtlpConfig = .{},

    pub fn exporterChosen(self: MetricProviderConfig) bool {
        return self.exporter_configured or self.exporter != .stdout;
    }
};

pub const LogProviderConfig = struct {
    exporter: ExporterKind = .stdout,
    otlp: OtlpConfig = .{},
};

/// BatchSpanProcessor knobs sourced from the `OTEL_BSP_*` env-var family
/// (GAP-ENV-BSP, gitlab #33). Mirrors `BatchSpanProcessorOptions` field
/// for field so a future caller can construct one with `.{
///     .schedule_delay_ms = cfg.bsp.schedule_delay_ms,
///     .export_timeout_ms = cfg.bsp.export_timeout_ms,
///     .max_queue_size = cfg.bsp.max_queue_size,
///     .max_export_batch_size = cfg.bsp.max_export_batch_size,
/// }`. Spec defaults (OpenTelemetry Specification, "Batching processor"):
///   schedule_delay        5_000 ms
///   export_timeout       30_000 ms
///   max_queue_size        2_048
///   max_export_batch_size   512
pub const BatchSpanProcessorConfig = struct {
    schedule_delay_ms: u64 = 5_000,
    export_timeout_ms: u64 = 30_000,
    max_queue_size: u32 = 2048,
    max_export_batch_size: u32 = 512,

    /// The specification requires positive sizes and a batch no larger than
    /// the queue. A zero size falls back to its default (a zero batch would
    /// never drain); a larger batch is reduced to the queue size.
    pub fn normalized(self: BatchSpanProcessorConfig) BatchSpanProcessorConfig {
        const defaults: BatchSpanProcessorConfig = .{};
        const queue = if (self.max_queue_size == 0) defaults.max_queue_size else self.max_queue_size;
        const batch = if (self.max_export_batch_size == 0) defaults.max_export_batch_size else self.max_export_batch_size;
        return .{
            .schedule_delay_ms = self.schedule_delay_ms,
            .export_timeout_ms = self.export_timeout_ms,
            .max_queue_size = queue,
            .max_export_batch_size = @min(batch, queue),
        };
    }
};

const default_export_interval_ms: u64 = 60_000;

/// PeriodicExportingMetricReader knobs sourced from
/// `OTEL_METRIC_EXPORT_INTERVAL` and `OTEL_METRIC_EXPORT_TIMEOUT`
/// (GAP-ENV-METRIC-INTERVAL, gitlab #35). `MeterProvider.initFromConfig`
/// hands them to the reader it owns. `export_timeout_ms` is passed to the
/// exporter's flush, but no built-in exporter enforces it. Spec defaults
/// (OpenTelemetry Specification, "Periodic exporting MetricReader"):
///   export_interval  60_000 ms
///   export_timeout   30_000 ms
pub const MetricReaderConfig = struct {
    export_interval_ms: u64 = default_export_interval_ms,
    export_timeout_ms: u64 = 30_000,
    /// Set when `export_interval_ms` was configured, so that the default
    /// value counts too and `metrics.interval_ms` is not consulted.
    interval_configured: bool = false,
};

/// A set of settings, for example `.initMany(&.{ .sampler, .disabled })`.
pub const Settings = std.EnumSet(Setting);

/// Names for `Config.explicit`. `timeout` and `endpoint` and so on belong to
/// the OTLP exporter of their signal.
pub const Setting = enum {
    disabled,
    log_level,
    propagator,
    sampler,
    sampler_arg,
    traces_exporter,
    metrics_exporter,
    logs_exporter,
    traces_endpoint,
    traces_protocol,
    traces_headers,
    traces_timeout,
    traces_compression,
    traces_insecure,
    traces_allow_loopback,
    metrics_endpoint,
    metrics_protocol,
    metrics_headers,
    metrics_timeout,
    metrics_compression,
    metrics_insecure,
    metrics_allow_loopback,
    logs_endpoint,
    logs_protocol,
    logs_headers,
    logs_timeout,
    logs_compression,
    logs_insecure,
    logs_allow_loopback,
    bsp_schedule_delay_ms,
    bsp_export_timeout_ms,
    bsp_max_queue_size,
    bsp_max_export_batch_size,
    metric_export_interval,
    metric_export_timeout,
};

pub const Config = struct {
    /// File-format version; matches the OTel declarative config 1.0.0 schema.
    file_format: []const u8 = "1.0.0",
    disabled: bool = false,
    /// Parsed but without effect: the SDK has no diagnostics logger of its
    /// own. Its few warnings go through `std.log` (scope `otel`), so the
    /// application's `std_options` decide what is shown.
    log_level: enum { trace, debug, info, warn, err } = .info,
    service_name: []const u8 = "",
    /// `key=value` pairs separated by commas. In code, values are taken as
    /// written, without percent-decoding, and `resolve` merges them by key
    /// into those of the environment.
    resource_attributes: []const u8 = "",
    /// Providers do not install a propagator; build one from this setting
    /// with `propagatorBundleFromConfig`.
    propagator: enum { tracecontext, baggage, b3, b3multi, jaeger, composite, none } = .composite,
    /// Comma-separated members when `OTEL_PROPAGATORS` is a list. Read only
    /// while `propagator` is `.composite`.
    propagator_list: []const u8 = "",
    traces: TraceProviderConfig = .{},
    metrics: MetricProviderConfig = .{},
    logs: LogProviderConfig = .{},
    /// `OTEL_BSP_*` env-var-driven BatchSpanProcessor knobs.
    /// GAP-ENV-BSP (#33).
    bsp: BatchSpanProcessorConfig = .{},
    /// `OTEL_METRIC_EXPORT_INTERVAL` / `_TIMEOUT` knobs for the
    /// PeriodicExportingMetricReader.
    /// GAP-ENV-METRIC-INTERVAL (#35).
    metric_reader: MetricReaderConfig = .{},
    /// Settings from code that apply even though they equal their default.
    /// `resolve` cannot tell a default value written in code from one left
    /// out, so it otherwise keeps what the environment or YAML says. For
    /// example, to always record: `.{ .explicit = .initOne(.sampler) }`, with
    /// `sampler` left at `.always_on`. The resolved `Config` keeps the set, so
    /// it can be passed to `resolve` again.
    explicit: Settings = .initEmpty(),

    // Ownership bookkeeping — set by loaders that duped from env / YAML.
    // Default Config{} uses static literals everywhere so the defaults
    // remain copy-free; only loaders that actually allocate flip these.
    file_format_owned: bool = false,
    service_name_owned: bool = false,
    resource_attributes_owned: bool = false,
    propagator_list_owned: bool = false,

    /// Reader settings with `metrics.interval_ms` folded in and a zero
    /// interval replaced by the default.
    pub fn effectiveMetricReader(self: *const Config) MetricReaderConfig {
        const reader = self.metric_reader;
        const configured = reader.interval_configured or reader.export_interval_ms != default_export_interval_ms;
        const interval = if (configured) reader.export_interval_ms else self.metrics.interval_ms;
        return .{
            .export_interval_ms = if (interval == 0) default_export_interval_ms else interval,
            .export_timeout_ms = reader.export_timeout_ms,
            .interval_configured = configured,
        };
    }

    /// `resolve` stores `resource_attributes` percent-encoded and owned. A
    /// list assigned in code is taken as written.
    pub fn resourceAttributesEncoding(self: *const Config) resource_mod.Encoding {
        return if (self.resource_attributes_owned) .percent else .literal;
    }

    pub fn validate(self: *const Config) !void {
        if (self.file_format.len == 0) return error.InvalidConfig;
        // L-7: NaN can pass the > / < comparisons (NaN comparisons are
        // always false), so a separate check is required.
        if (std.math.isNan(self.traces.sampler_arg)) return error.InvalidConfig;
        if (self.traces.sampler_arg < 0 or self.traces.sampler_arg > 1.0) return error.InvalidConfig;

        // L-6: Cap the OTLP timeout at a sane upper bound for every signal.
        if (self.traces.otlp.timeout_ms > max_otlp_timeout_ms) return error.InvalidConfig;
        if (self.metrics.otlp.timeout_ms > max_otlp_timeout_ms) return error.InvalidConfig;
        if (self.logs.otlp.timeout_ms > max_otlp_timeout_ms) return error.InvalidConfig;

        // M-5: Endpoint scheme/host validation per signal.
        try validateEndpoint(self.traces.otlp.endpoint, self.traces.otlp.allow_loopback);
        try validateEndpoint(self.metrics.otlp.endpoint, self.metrics.otlp.allow_loopback);
        try validateEndpoint(self.logs.otlp.endpoint, self.logs.otlp.allow_loopback);
    }

    /// Frees every string field that a loader (env / YAML) allocated. Safe
    /// to call on a default Config{} (no-op because every `*_owned` flag is
    /// false). Idempotent: clears the flags as it goes so a double-free
    /// never happens.
    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        if (self.file_format_owned) {
            allocator.free(self.file_format);
            self.file_format = "";
            self.file_format_owned = false;
        }
        if (self.service_name_owned) {
            allocator.free(self.service_name);
            self.service_name = "";
            self.service_name_owned = false;
        }
        if (self.resource_attributes_owned) {
            allocator.free(self.resource_attributes);
            self.resource_attributes = "";
            self.resource_attributes_owned = false;
        }
        if (self.propagator_list_owned) {
            allocator.free(self.propagator_list);
            self.propagator_list = "";
            self.propagator_list_owned = false;
        }
        deinitOtlp(&self.traces.otlp, allocator);
        deinitOtlp(&self.metrics.otlp, allocator);
        deinitOtlp(&self.logs.otlp, allocator);
    }
};

fn deinitOtlp(o: *OtlpConfig, allocator: std.mem.Allocator) void {
    if (o.endpoint_owned) {
        allocator.free(o.endpoint);
        o.endpoint = "";
        o.endpoint_owned = false;
    }
    if (o.headers_owned) {
        if (o.headers) |h| allocator.free(h);
        o.headers = null;
        o.headers_owned = false;
    }
}

/// Free `dst`'s current value (if owned) and replace it with an
/// allocator-owned copy of `value`. Use whenever a loader writes a
/// string that may have been previously set by an earlier layer.
fn setOwnedString(dst: *[]const u8, owned_flag: *bool, allocator: std.mem.Allocator, value: []const u8) !void {
    const dup = try allocator.dupe(u8, value);
    if (owned_flag.*) allocator.free(dst.*);
    dst.* = dup;
    owned_flag.* = true;
}

fn setOwnedOptionalString(dst: *?[]const u8, owned_flag: *bool, allocator: std.mem.Allocator, value: []const u8) !void {
    const dup = try allocator.dupe(u8, value);
    if (owned_flag.* and dst.* != null) allocator.free(dst.*.?);
    dst.* = dup;
    owned_flag.* = true;
}

fn setOwnedEndpoint(otlp: *OtlpConfig, allocator: std.mem.Allocator, value: []const u8) !void {
    try setOwnedString(&otlp.endpoint, &otlp.endpoint_owned, allocator, value);
}

fn setOwnedHeaders(otlp: *OtlpConfig, allocator: std.mem.Allocator, value: []const u8) !void {
    try setOwnedOptionalString(&otlp.headers, &otlp.headers_owned, allocator, value);
}

/// Re-export of the process environment map type. Zig 0.16 publishes it
/// as `std.process.Environ.Map`; we alias here so tests and callers can
/// reference `otel.sdk.config.EnvMap` without coupling to that path.
pub const EnvMap = std.process.Environ.Map;

/// Build a Config by layering: defaults → env → YAML file → caller overrides.
///
/// Reads the live process environment. That needs libc, Windows, or an
/// executable started by Zig's own startup code; anywhere else (for example
/// a Linux library built without libc and loaded by a foreign program) it
/// returns `error.EnvironmentUnavailable`, and the caller passes the
/// environment to `resolveWithEnvMap` instead. The same goes for a program
/// without libc that replaced `std.Options.debug_threaded_io`.
///
/// With libc, no other thread may call `setenv`, `putenv` or `unsetenv`
/// during this call, as for `getenv` itself.
///
/// Variables set to an empty value count as unset.
///
/// Ownership: every string field that env or YAML populates becomes
/// allocator-owned. Callers MUST call `cfg.deinit(allocator)` to free.
pub fn resolve(allocator: std.mem.Allocator, user_overrides: ?Config) !Config {
    var env_map = try environ_mod.capture(allocator);
    defer env_map.deinit();
    return resolveWithEnvMap(allocator, user_overrides, &env_map);
}

/// `resolve` with an environment supplied by the caller, typically
/// `init.environ_map` from `pub fn main(init: std.process.Init)`. The process
/// environment is not consulted. `env_map` is only borrowed for the call.
///
/// Ownership is the same as for `resolve`.
pub fn resolveWithEnvMap(allocator: std.mem.Allocator, user_overrides: ?Config, env_map: *const EnvMap) !Config {
    var cfg: Config = .{};
    errdefer cfg.deinit(allocator);

    try applyEnvFromMap(&cfg, allocator, env_map);

    if (environ_mod.lookup(env_map, "OTEL_CONFIG_FILE")) |path| {
        // The limit counts as exceeded once it is reached.
        const data = try std.Io.Dir.cwd().readFileAlloc(sync.io(), path, allocator, .limited(max_config_file_bytes + 1));
        defer allocator.free(data);
        if (build_options.use_devnw_config) {
            try applyYamlStringDevnw(&cfg, allocator, data);
        } else {
            try applyYamlString(&cfg, allocator, data);
        }
    }

    // Checked here once, so that the providers do not each report it.
    if (!try resource_mod.checkAttributes(allocator, cfg.resource_attributes, .percent)) {
        try setOwnedString(&cfg.resource_attributes, &cfg.resource_attributes_owned, allocator, "");
    }

    if (user_overrides) |o| try applyOverrides(&cfg, allocator, o);
    try adoptServiceName(&cfg, allocator);

    try cfg.validate();
    return cfg;
}

/// Without an explicit service name, take `service.name` from the resource
/// attributes. Callers that supply a default of their own when
/// `cfg.service_name` is empty then do not replace a configured name.
fn adoptServiceName(cfg: *Config, allocator: std.mem.Allocator) !void {
    if (cfg.service_name.len > 0 or cfg.resource_attributes.len == 0) return;
    const name = try resource_mod.findAttribute(allocator, cfg.resource_attributes, .percent, semconv.service_name) orelse return;
    defer allocator.free(name);
    try setOwnedString(&cfg.service_name, &cfg.service_name_owned, allocator, name);
}

/// Populate `cfg` from a process EnvMap. Every string slice stored on
/// `cfg` is duped from the map and tracked as allocator-owned, so a
/// subsequent map mutation or free leaves `cfg` intact.
///
/// Test-friendly: callers that don't want the live process environment
/// can pass a synthetic `EnvMap`.
pub fn applyEnvFromMap(cfg: *Config, allocator: std.mem.Allocator, env_map: *const EnvMap) !void {
    if (environ_mod.lookup(env_map, "OTEL_SDK_DISABLED")) |v| {
        cfg.disabled = parseBool(v) orelse cfg.disabled;
    }
    if (environ_mod.lookup(env_map, "OTEL_LOG_LEVEL")) |v| applyLogLevel(cfg, v);
    if (environ_mod.lookup(env_map, "OTEL_TRACES_SAMPLER")) |v| {
        applySampler(cfg, v);
    }
    if (environ_mod.lookup(env_map, "OTEL_TRACES_SAMPLER_ARG")) |v| {
        // The specification requires an invalid argument to be reported and
        // otherwise treated as not set, unlike the same mistake in code.
        if (parseSamplingRatio(v)) |ratio| {
            cfg.traces.sampler_arg = ratio;
        } else {
            log.warn("ignoring OTEL_TRACES_SAMPLER_ARG: not a number between 0 and 1", .{});
        }
    }
    if (environ_mod.lookup(env_map, "OTEL_TRACES_EXPORTER")) |v| {
        cfg.traces.exporter = ExporterKind.fromString(v);
    }
    if (environ_mod.lookup(env_map, "OTEL_METRICS_EXPORTER")) |v| {
        setMetricExporter(cfg, v);
    }
    if (environ_mod.lookup(env_map, "OTEL_LOGS_EXPORTER")) |v| {
        cfg.logs.exporter = ExporterKind.fromString(v);
    }
    if (environ_mod.lookup(env_map, "OTEL_EXPORTER_OTLP_ENDPOINT")) |v| {
        try setOwnedEndpoint(&cfg.traces.otlp, allocator, v);
        try setOwnedEndpoint(&cfg.metrics.otlp, allocator, v);
        try setOwnedEndpoint(&cfg.logs.otlp, allocator, v);
    }
    if (environ_mod.lookup(env_map, "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT")) |v| try setOwnedEndpoint(&cfg.traces.otlp, allocator, v);
    if (environ_mod.lookup(env_map, "OTEL_EXPORTER_OTLP_METRICS_ENDPOINT")) |v| try setOwnedEndpoint(&cfg.metrics.otlp, allocator, v);
    if (environ_mod.lookup(env_map, "OTEL_EXPORTER_OTLP_LOGS_ENDPOINT")) |v| try setOwnedEndpoint(&cfg.logs.otlp, allocator, v);

    if (environ_mod.lookup(env_map, "OTEL_EXPORTER_OTLP_PROTOCOL")) |v| {
        if (Protocol.fromString(v)) |p| {
            cfg.traces.otlp.protocol = p;
            cfg.metrics.otlp.protocol = p;
            cfg.logs.otlp.protocol = p;
        }
    }
    if (environ_mod.lookup(env_map, "OTEL_EXPORTER_OTLP_TIMEOUT")) |v| {
        const ms = std.fmt.parseInt(u64, v, 10) catch null;
        if (ms) |m| {
            cfg.traces.otlp.timeout_ms = m;
            cfg.metrics.otlp.timeout_ms = m;
            cfg.logs.otlp.timeout_ms = m;
        }
    }
    if (environ_mod.lookup(env_map, "OTEL_EXPORTER_OTLP_HEADERS")) |v| {
        try setOwnedHeaders(&cfg.traces.otlp, allocator, v);
        try setOwnedHeaders(&cfg.metrics.otlp, allocator, v);
        try setOwnedHeaders(&cfg.logs.otlp, allocator, v);
    }
    if (environ_mod.lookup(env_map, "OTEL_SERVICE_NAME")) |v| {
        try setOwnedString(&cfg.service_name, &cfg.service_name_owned, allocator, v);
    }
    if (environ_mod.lookup(env_map, "OTEL_RESOURCE_ATTRIBUTES")) |v| {
        try setOwnedString(&cfg.resource_attributes, &cfg.resource_attributes_owned, allocator, v);
    }
    if (environ_mod.lookup(env_map, "OTEL_PROPAGATORS")) |v| {
        // OTEL_PROPAGATORS may be a single token or a comma-separated
        // list. The single-token branch maps directly onto a single
        // configured propagator; a multi-token list selects the
        // built-in `composite` configuration that wraps the listed
        // members. Unknown tokens are ignored (spec: "implementations
        // SHOULD support multiple values"). The `none` token disables
        // propagation entirely.
        const trimmed = std.mem.trim(u8, v, " \t");
        if (std.mem.indexOfScalar(u8, trimmed, ',') == null) {
            // Single token — fast path for the common case.
            if (std.mem.eql(u8, trimmed, "tracecontext")) cfg.propagator = .tracecontext;
            if (std.mem.eql(u8, trimmed, "baggage")) cfg.propagator = .baggage;
            if (std.mem.eql(u8, trimmed, "b3")) cfg.propagator = .b3;
            if (std.mem.eql(u8, trimmed, "b3multi")) cfg.propagator = .b3multi;
            if (std.mem.eql(u8, trimmed, "jaeger")) cfg.propagator = .jaeger;
            if (std.mem.eql(u8, trimmed, "none")) cfg.propagator = .none;
        } else {
            cfg.propagator = .composite;
            try setOwnedString(&cfg.propagator_list, &cfg.propagator_list_owned, allocator, trimmed);
        }
    }

    // GAP-ENV-BSP (#33): OTEL_BSP_* env-var family. Spec calls for
    // graceful fallback on malformed values — empty string,
    // non-numeric, or negative numbers all leave the default in
    // place rather than failing config load.
    if (parseU64Env(env_map, "OTEL_BSP_SCHEDULE_DELAY")) |ms| cfg.bsp.schedule_delay_ms = ms;
    if (parseU64Env(env_map, "OTEL_BSP_EXPORT_TIMEOUT")) |ms| cfg.bsp.export_timeout_ms = ms;
    if (parseU32Env(env_map, "OTEL_BSP_MAX_QUEUE_SIZE")) |n| cfg.bsp.max_queue_size = n;
    if (parseU32Env(env_map, "OTEL_BSP_MAX_EXPORT_BATCH_SIZE")) |n| cfg.bsp.max_export_batch_size = n;

    // GAP-ENV-METRIC-INTERVAL (#35): OTEL_METRIC_EXPORT_* env vars.
    if (parseU64Env(env_map, "OTEL_METRIC_EXPORT_INTERVAL")) |ms| setMetricInterval(cfg, ms);
    if (parseU64Env(env_map, "OTEL_METRIC_EXPORT_TIMEOUT")) |ms| cfg.metric_reader.export_timeout_ms = ms;
}

fn applySampler(cfg: *Config, name: []const u8) void {
    if (SamplerKind.fromString(name)) |kind| {
        cfg.traces.sampler = kind;
    } else if (name.len > 0) {
        log.warn("ignoring the configured trace sampler: unknown name", .{});
    }
}

fn parseSamplingRatio(v: []const u8) ?f64 {
    const ratio = std.fmt.parseFloat(f64, v) catch return null;
    // Written so that NaN fails too.
    return if (ratio >= 0 and ratio <= 1) ratio else null;
}

fn setMetricExporter(cfg: *Config, name: []const u8) void {
    cfg.metrics.exporter = ExporterKind.fromString(name);
    cfg.metrics.exporter_configured = true;
}

/// Set both spellings so that a later layer replaces an earlier one.
fn setMetricInterval(cfg: *Config, ms: u64) void {
    cfg.metrics.interval_ms = ms;
    cfg.metric_reader.export_interval_ms = ms;
    cfg.metric_reader.interval_configured = true;
}

/// True for a missing value too. In YAML, null means not set.
fn isYamlNull(value: []const u8) bool {
    for ([_][]const u8{ "", "~", "null", "Null", "NULL" }) |spelling| {
        if (std.mem.eql(u8, value, spelling)) return true;
    }
    return false;
}

/// A `sampler_arg` from YAML, already unquoted. Unlike the environment
/// variable, a wrong value in a file is an error; `validate` checks its range.
fn parseYamlRatio(value: []const u8) error{InvalidConfig}!f64 {
    return std.fmt.parseFloat(f64, value) catch error.InvalidConfig;
}

/// Parse an env-var value as a `u64`. Returns `null` when the var is
/// absent, empty, or fails `parseInt` (negative, non-numeric, …). The
/// spec is deliberate that misconfigured numeric env vars must not
/// crash the SDK; falling back to the in-struct default keeps the
/// process running with sane behaviour.
fn parseU64Env(env_map: *const EnvMap, name: []const u8) ?u64 {
    const v = environ_mod.lookup(env_map, name) orelse return null;
    return std.fmt.parseInt(u64, v, 10) catch null;
}

/// `parseU64Env` for `u32` fields (queue / batch sizes).
fn parseU32Env(env_map: *const EnvMap, name: []const u8) ?u32 {
    const v = environ_mod.lookup(env_map, name) orelse return null;
    return std.fmt.parseInt(u32, v, 10) catch null;
}

fn parseBool(v: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(v, "true")) return true;
    if (std.ascii.eqlIgnoreCase(v, "1")) return true;
    if (std.ascii.eqlIgnoreCase(v, "false")) return false;
    if (std.ascii.eqlIgnoreCase(v, "0")) return false;
    return null;
}

/// Minimal YAML subset: top-level mapping plus one level of nesting.
/// Sufficient for the OpenTelemetry declarative config schema's shallow
/// scenarios. Documented as a strict subset in docs/SPEC_COMPLIANCE.md.
///
/// Ownership: every string field copied into `cfg` is duped with
/// `allocator`. The `source` slice may be freed immediately after this
/// returns; `Config.deinit(allocator)` releases the duped strings.
pub fn applyYamlString(cfg: *Config, allocator: std.mem.Allocator, source: []const u8) !void {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var current_section: []const u8 = "";
    while (lines.next()) |raw_line| {
        const line = stripComment(raw_line);
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;

        const indent = countIndent(line);
        if (indent == 0) {
            const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return error.InvalidConfig;
            current_section = std.mem.trim(u8, trimmed[0..colon], " \t");
            const value = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");
            if (value.len > 0) {
                try applyKv(cfg, allocator, current_section, "", value);
                current_section = "";
            }
        } else {
            const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return error.InvalidConfig;
            const key = std.mem.trim(u8, trimmed[0..colon], " \t");
            const value = std.mem.trim(u8, trimmed[colon + 1 ..], " \t");
            try applyKv(cfg, allocator, current_section, key, value);
        }
    }
}

fn applyKv(cfg: *Config, allocator: std.mem.Allocator, section: []const u8, key: []const u8, value: []const u8) !void {
    if (section.len == 0) {
        if (std.mem.eql(u8, key, "")) {
            // Top-level scalar in line `disabled: true`-style pre-processed.
            // Nothing to do; handled by caller.
            return;
        }
    }
    if (std.mem.eql(u8, section, "") and key.len == 0) return;

    if (std.mem.eql(u8, section, "disabled")) {
        cfg.disabled = parseBool(value) orelse cfg.disabled;
        return;
    }
    if (std.mem.eql(u8, section, "log_level")) {
        applyLogLevel(cfg, value);
        return;
    }
    if (std.mem.eql(u8, section, "file_format")) {
        try setOwnedString(&cfg.file_format, &cfg.file_format_owned, allocator, unquote(value));
        return;
    }
    if (std.mem.eql(u8, section, "service_name")) {
        try setOwnedString(&cfg.service_name, &cfg.service_name_owned, allocator, unquote(value));
        return;
    }

    if (std.mem.eql(u8, section, "tracer_provider") or std.mem.eql(u8, section, "traces")) {
        try applyTraceKey(cfg, allocator, key, value);
        return;
    }
    if (std.mem.eql(u8, section, "meter_provider") or std.mem.eql(u8, section, "metrics")) {
        try applyMetricKey(cfg, allocator, key, value);
        return;
    }
    if (std.mem.eql(u8, section, "logger_provider") or std.mem.eql(u8, section, "logs")) {
        try applyLogKey(cfg, allocator, key, value);
        return;
    }
}

fn applyTraceKey(cfg: *Config, allocator: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "sampler")) {
        applySampler(cfg, unquote(value));
    } else if (std.mem.eql(u8, key, "sampler_arg")) {
        if (!isYamlNull(value)) cfg.traces.sampler_arg = try parseYamlRatio(unquote(value));
    } else if (std.mem.eql(u8, key, "exporter")) {
        cfg.traces.exporter = ExporterKind.fromString(unquote(value));
    } else if (std.mem.eql(u8, key, "endpoint")) {
        try setOwnedEndpoint(&cfg.traces.otlp, allocator, unquote(value));
    } else if (std.mem.eql(u8, key, "protocol")) {
        if (Protocol.fromString(unquote(value))) |p| cfg.traces.otlp.protocol = p;
    } else if (std.mem.eql(u8, key, "timeout")) {
        if (std.fmt.parseInt(u64, value, 10)) |m| cfg.traces.otlp.timeout_ms = m else |_| {}
    }
}

fn applyMetricKey(cfg: *Config, allocator: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "exporter")) {
        setMetricExporter(cfg, unquote(value));
    } else if (std.mem.eql(u8, key, "interval")) {
        if (std.fmt.parseInt(u64, value, 10)) |ms| setMetricInterval(cfg, ms) else |_| {}
    } else if (std.mem.eql(u8, key, "endpoint")) {
        try setOwnedEndpoint(&cfg.metrics.otlp, allocator, unquote(value));
    }
}

fn applyLogKey(cfg: *Config, allocator: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    if (std.mem.eql(u8, key, "exporter")) {
        cfg.logs.exporter = ExporterKind.fromString(unquote(value));
    } else if (std.mem.eql(u8, key, "endpoint")) {
        try setOwnedEndpoint(&cfg.logs.otlp, allocator, unquote(value));
    }
}

/// Apply the settings from code, which win over the environment and YAML. A
/// field counts as set when it differs from its default or is listed in
/// `o.explicit`. Slices in `o` belong to the caller and are copied, so that
/// `Config.deinit` can free uniformly.
fn applyOverrides(cfg: *Config, allocator: std.mem.Allocator, o: Config) !void {
    const defaults: Config = .{};
    cfg.explicit = o.explicit;
    if (!std.mem.eql(u8, o.file_format, defaults.file_format)) {
        try setOwnedString(&cfg.file_format, &cfg.file_format_owned, allocator, o.file_format);
    }
    try overrideResource(cfg, allocator, o);
    override(&cfg.disabled, o.disabled, defaults.disabled, isExplicit(o, .disabled));
    override(&cfg.log_level, o.log_level, defaults.log_level, isExplicit(o, .log_level));
    override(&cfg.traces.sampler, o.traces.sampler, defaults.traces.sampler, isExplicit(o, .sampler));
    override(&cfg.traces.sampler_arg, o.traces.sampler_arg, defaults.traces.sampler_arg, isExplicit(o, .sampler_arg));
    override(&cfg.traces.exporter, o.traces.exporter, defaults.traces.exporter, isExplicit(o, .traces_exporter));
    override(&cfg.logs.exporter, o.logs.exporter, defaults.logs.exporter, isExplicit(o, .logs_exporter));
    if (o.metrics.exporterChosen() or isExplicit(o, .metrics_exporter)) {
        cfg.metrics.exporter = o.metrics.exporter;
        cfg.metrics.exporter_configured = true;
    }

    try overridePropagator(cfg, allocator, o);
    inline for (.{ "traces", "metrics", "logs" }) |signal| {
        try overrideOtlp(&@field(cfg, signal).otlp, allocator, o, signal);
    }
    inline for (@typeInfo(BatchSpanProcessorConfig).@"struct".fields) |field| {
        const explicit = isExplicit(o, @field(Setting, "bsp_" ++ field.name));
        override(&@field(cfg.bsp, field.name), @field(o.bsp, field.name), @field(defaults.bsp, field.name), explicit);
    }

    const reader = o.effectiveMetricReader();
    if (reader.interval_configured or o.metrics.interval_ms != defaults.metrics.interval_ms or isExplicit(o, .metric_export_interval)) {
        setMetricInterval(cfg, reader.export_interval_ms);
    }
    override(&cfg.metric_reader.export_timeout_ms, reader.export_timeout_ms, defaults.metric_reader.export_timeout_ms, isExplicit(o, .metric_export_timeout));
}

fn isExplicit(o: Config, setting: Setting) bool {
    return o.explicit.contains(setting);
}

fn override(dst: anytype, value: @TypeOf(dst.*), default: @TypeOf(dst.*), explicit: bool) void {
    if (explicit or value != default) dst.* = value;
}

/// Merge the attributes from code into the configured ones. A `service.name`
/// among them wins over the configured service name, like any value from code,
/// and `o.service_name` wins over both.
fn overrideResource(cfg: *Config, allocator: std.mem.Allocator, o: Config) !void {
    // `o` can itself come from `resolve`.
    const encoding = o.resourceAttributesEncoding();
    if (o.resource_attributes.len > 0 and try resource_mod.checkAttributes(allocator, o.resource_attributes, encoding)) {
        const merged = try resource_mod.mergeAttributes(allocator, cfg.resource_attributes, o.resource_attributes, encoding);
        defer allocator.free(merged);
        try setOwnedString(&cfg.resource_attributes, &cfg.resource_attributes_owned, allocator, merged);

        if (try resource_mod.findAttribute(allocator, o.resource_attributes, encoding, semconv.service_name)) |name| {
            defer allocator.free(name);
            if (name.len > 0) try setOwnedString(&cfg.service_name, &cfg.service_name_owned, allocator, name);
        }
    }
    if (o.service_name.len > 0) {
        try setOwnedString(&cfg.service_name, &cfg.service_name_owned, allocator, o.service_name);
    }
}

fn overridePropagator(cfg: *Config, allocator: std.mem.Allocator, o: Config) !void {
    const defaults: Config = .{};
    if (o.propagator_list.len == 0) {
        if (o.propagator == defaults.propagator and !isExplicit(o, .propagator)) return;
        cfg.propagator = o.propagator;
        return setOwnedString(&cfg.propagator_list, &cfg.propagator_list_owned, allocator, "");
    }
    cfg.propagator = .composite;
    try setOwnedString(&cfg.propagator_list, &cfg.propagator_list_owned, allocator, o.propagator_list);
}

fn overrideOtlp(otlp: *OtlpConfig, allocator: std.mem.Allocator, o: Config, comptime signal: []const u8) !void {
    const defaults: OtlpConfig = .{};
    const code: OtlpConfig = @field(o, signal).otlp;
    const endpoint_set = code.endpoint.len > 0 and !std.mem.eql(u8, code.endpoint, defaults.endpoint);
    if (endpoint_set or isExplicit(o, @field(Setting, signal ++ "_endpoint"))) {
        try setOwnedEndpoint(otlp, allocator, code.endpoint);
    }
    if (code.headers) |headers| {
        try setOwnedHeaders(otlp, allocator, headers);
    } else if (isExplicit(o, @field(Setting, signal ++ "_headers"))) {
        if (otlp.headers_owned) allocator.free(otlp.headers.?);
        otlp.headers = null;
        otlp.headers_owned = false;
    }
    override(&otlp.protocol, code.protocol, defaults.protocol, isExplicit(o, @field(Setting, signal ++ "_protocol")));
    override(&otlp.timeout_ms, code.timeout_ms, defaults.timeout_ms, isExplicit(o, @field(Setting, signal ++ "_timeout")));
    override(&otlp.compression, code.compression, defaults.compression, isExplicit(o, @field(Setting, signal ++ "_compression")));
    override(&otlp.insecure, code.insecure, defaults.insecure, isExplicit(o, @field(Setting, signal ++ "_insecure")));
    override(&otlp.allow_loopback, code.allow_loopback, defaults.allow_loopback, isExplicit(o, @field(Setting, signal ++ "_allow_loopback")));
}

fn stripComment(line: []const u8) []const u8 {
    var in_quote = false;
    for (line, 0..) |c, i| {
        if (c == '"') in_quote = !in_quote;
        if (c == '#' and !in_quote) return line[0..i];
    }
    return line;
}

fn countIndent(line: []const u8) usize {
    var n: usize = 0;
    for (line) |c| {
        if (c == ' ') n += 1 else if (c == '\t') n += 4 else break;
    }
    return n;
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and (s[0] == '"' and s[s.len - 1] == '"')) return s[1 .. s.len - 1];
    if (s.len >= 2 and (s[0] == '\'' and s[s.len - 1] == '\'')) return s[1 .. s.len - 1];
    return s;
}

/// DevNW yaml-backed loader. Active only when the `otel_use_devnw_config`
/// build option is true; otherwise it returns `error.UnsupportedTransport`
/// so callers can detect the misconfiguration. The DevNW yaml package
/// surfaces a typed `Value` union (null/bool/int/float/str/seq/map) via
/// `loadAll` + `resolveToValue`; we walk the top-level map and the three
/// known provider sub-maps to populate the in-repo `Config`.
pub fn applyYamlStringDevnw(cfg: *Config, allocator: std.mem.Allocator, source: []const u8) !void {
    // The comptime branch in `devnw_loader` materialises the off-branch
    // implementation when the flag is off, so callers always see the same
    // signature and the dep is never resolved.
    return devnw_loader.apply(cfg, allocator, source);
}

fn applyLogLevel(cfg: *Config, s: []const u8) void {
    if (std.mem.eql(u8, s, "trace")) cfg.log_level = .trace;
    if (std.mem.eql(u8, s, "debug")) cfg.log_level = .debug;
    if (std.mem.eql(u8, s, "info")) cfg.log_level = .info;
    if (std.mem.eql(u8, s, "warn")) cfg.log_level = .warn;
    if (std.mem.eql(u8, s, "error")) cfg.log_level = .err;
}

// ----- DevNW yaml Value helpers (compiled only when the dep is wired). -----
//
// Wrapping the helpers in a comptime-gated namespace keeps every reference
// to `devnw_yaml.Value` (and its `.map` payload type) out of the compile
// graph when `use_devnw_config` is false. The empty-namespace branch keeps
// the symbol resolvable so the dispatch above type-checks in either mode.

const devnw_loader = if (build_options.use_devnw_config) struct {
    const Pairs = @TypeOf(@as(devnw_yaml.Value, .{ .map = &.{} }).map);

    fn apply(cfg: *Config, allocator: std.mem.Allocator, source: []const u8) !void {
        var docs = try devnw_yaml.loadAll(allocator, source, .{});
        defer {
            for (docs) |*d| d.deinit();
            allocator.free(docs);
        }
        if (docs.len == 0) return;

        tagQuotedSamplerArg(docs[0].inner.nodes.items);
        var root = try devnw_yaml.resolveToValue(allocator, &docs[0], .{});
        defer devnw_yaml.freeValue(allocator, &root);

        const top = mapOf(root) orelse return;

        if (lookupString(top, "file_format")) |s| try setOwnedString(&cfg.file_format, &cfg.file_format_owned, allocator, s);
        if (lookupString(top, "service_name")) |s| try setOwnedString(&cfg.service_name, &cfg.service_name_owned, allocator, s);
        if (lookupBool(top, "disabled")) |b| cfg.disabled = b;
        if (lookupString(top, "log_level")) |s| applyLogLevel(cfg, s);

        if (lookupTable(top, "tracer_provider") orelse lookupTable(top, "traces")) |t| {
            if (lookupString(t, "sampler")) |s| applySampler(cfg, s);
            if (lookupValue(t, "sampler_arg")) |v| try applySamplerArg(cfg, v);
            if (lookupString(t, "exporter")) |s| cfg.traces.exporter = ExporterKind.fromString(s);
            if (lookupString(t, "endpoint")) |s| try setOwnedEndpoint(&cfg.traces.otlp, allocator, s);
            if (lookupString(t, "protocol")) |s| {
                if (Protocol.fromString(s)) |p| cfg.traces.otlp.protocol = p;
            }
            if (lookupInt(t, "timeout")) |n| {
                if (std.math.cast(u64, n)) |ms| cfg.traces.otlp.timeout_ms = ms;
            }
        }
        if (lookupTable(top, "meter_provider") orelse lookupTable(top, "metrics")) |t| {
            if (lookupString(t, "exporter")) |s| setMetricExporter(cfg, s);
            if (lookupString(t, "endpoint")) |s| try setOwnedEndpoint(&cfg.metrics.otlp, allocator, s);
            if (lookupInt(t, "interval")) |n| {
                if (std.math.cast(u64, n)) |ms| setMetricInterval(cfg, ms);
            }
        }
        if (lookupTable(top, "logger_provider") orelse lookupTable(top, "logs")) |t| {
            if (lookupString(t, "exporter")) |s| cfg.logs.exporter = ExporterKind.fromString(s);
            if (lookupString(t, "endpoint")) |s| try setOwnedEndpoint(&cfg.logs.otlp, allocator, s);
        }
    }

    /// Quoted scalars are strings in YAML, but `resolveToValue` ignores the
    /// quotes and reads "" or "null" as null, which would mean not set.
    fn tagQuotedSamplerArg(nodes: anytype) void {
        for (nodes) |node| {
            if (node != .m) continue;
            for (node.m.items) |pair| {
                const key = nodes[pair.k];
                if (key != .s or !std.mem.eql(u8, key.s.v, "sampler_arg")) continue;
                const value = &nodes[pair.v];
                if (value.* == .s and value.s.style != .plain) value.s.meta.tag = "tag:yaml.org,2002:str";
            }
        }
    }

    fn mapOf(v: devnw_yaml.Value) ?Pairs {
        return switch (v) {
            .map => |m| m,
            else => null,
        };
    }

    fn lookupValue(pairs: Pairs, key: []const u8) ?devnw_yaml.Value {
        for (pairs) |kv| {
            switch (kv.k) {
                .str => |s| if (std.mem.eql(u8, s, key)) return kv.v,
                else => {},
            }
        }
        return null;
    }

    fn lookupString(pairs: Pairs, key: []const u8) ?[]const u8 {
        const v = lookupValue(pairs, key) orelse return null;
        return switch (v) {
            .str => |s| s,
            else => null,
        };
    }

    fn lookupBool(pairs: Pairs, key: []const u8) ?bool {
        const v = lookupValue(pairs, key) orelse return null;
        return switch (v) {
            .bool => |b| b,
            else => null,
        };
    }

    fn lookupInt(pairs: Pairs, key: []const u8) ?i64 {
        const v = lookupValue(pairs, key) orelse return null;
        return switch (v) {
            .int => |n| n,
            else => null,
        };
    }

    fn applySamplerArg(cfg: *Config, v: devnw_yaml.Value) error{InvalidConfig}!void {
        cfg.traces.sampler_arg = switch (v) {
            .null => return,
            .float => |n| n,
            .int => |n| @floatFromInt(n),
            .str => |s| try parseYamlRatio(s),
            else => return error.InvalidConfig,
        };
    }

    fn lookupTable(pairs: Pairs, key: []const u8) ?Pairs {
        const v = lookupValue(pairs, key) orelse return null;
        return switch (v) {
            .map => |m| m,
            else => null,
        };
    }
} else struct {
    fn apply(_: *Config, _: std.mem.Allocator, _: []const u8) !void {
        return error.UnsupportedTransport;
    }
};

// ----- Propagator factory (GAP-PROPAGATOR-* family) -----------------
//
// The parsed `Config.propagator` enum names a propagator
// configuration; this factory turns that enum into a runtime-
// dispatched `Composite` with the appropriate member propagators.
// The supported tokens are:
//
//   tracecontext   → [tracecontext]
//   baggage        → [baggage]
//   b3             → [b3 single header]
//   b3multi        → [b3 multi header]
//   jaeger         → [jaeger uber-trace-id + uberctx baggage]
//   composite      → default = [tracecontext, baggage]
//   none           → []  (no-op propagator)
//
// `OTEL_PROPAGATORS` may also be a comma-separated list (e.g.
// `tracecontext,baggage,b3multi`); when it is, `applyEnvFromMap`
// flips `cfg.propagator = .composite`, keeps the list in
// `cfg.propagator_list`, and `propagatorBundleFromEnvList` parses it. Both paths return the same
// `PropagatorBundle`, which owns the `members` slice and frees it on
// `deinit`.

pub const PropagatorBundle = struct {
    members: []propagator_mod.TextMapPropagator,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *PropagatorBundle) void {
        if (self.members.len > 0) self.allocator.free(self.members);
        self.members = &.{};
    }

    /// Borrow a `Composite` view for the bundle's lifetime. The slice
    /// returned by `members` is borrowed; do not free until after the
    /// `Composite` value falls out of scope.
    pub fn composite(self: *const PropagatorBundle) propagator_mod.Composite {
        return propagator_mod.Composite.init(self.members);
    }
};

/// Build a propagator bundle from the parsed enum *and*, if present,
/// the raw `OTEL_PROPAGATORS` env var (so comma-separated lists end
/// up as a real composite). Pass `env_map = null` to use only the
/// settings kept in `cfg` (the `Config`-only construction path).
pub fn propagatorBundleFromConfig(
    allocator: std.mem.Allocator,
    cfg: *const Config,
    env_map: ?*const EnvMap,
) !PropagatorBundle {
    if (env_map) |em| {
        if (em.get("OTEL_PROPAGATORS")) |raw| {
            return propagatorBundleFromEnvList(allocator, raw);
        }
    }
    if (cfg.propagator == .composite and cfg.propagator_list.len > 0) {
        return propagatorBundleFromEnvList(allocator, cfg.propagator_list);
    }
    return propagatorBundleFromEnum(allocator, cfg.propagator);
}

/// Build a propagator bundle from a single enum value. Used by
/// callers that already have a `Config` with the propagator field
/// set (no env var to re-parse).
pub fn propagatorBundleFromEnum(
    allocator: std.mem.Allocator,
    which: @TypeOf(@as(Config, .{}).propagator),
) !PropagatorBundle {
    var members = std.ArrayList(propagator_mod.TextMapPropagator).empty;
    errdefer members.deinit(allocator);

    switch (which) {
        .tracecontext => try members.append(allocator, propagator_mod.trace_context),
        .baggage => try members.append(allocator, propagator_mod.baggage),
        .b3 => try members.append(allocator, b3_propagator.single_header),
        .b3multi => try members.append(allocator, b3_propagator.multi_header),
        .jaeger => try members.append(allocator, jaeger_propagator.propagator),
        .composite => {
            try members.append(allocator, propagator_mod.trace_context);
            try members.append(allocator, propagator_mod.baggage);
        },
        .none => {},
    }
    const owned = try members.toOwnedSlice(allocator);
    return .{ .members = owned, .allocator = allocator };
}

/// Parse a comma-separated `OTEL_PROPAGATORS` value into a bundle.
/// Unknown tokens are skipped (per spec). The `none` token short-
/// circuits the rest of the list and yields an empty bundle.
pub fn propagatorBundleFromEnvList(
    allocator: std.mem.Allocator,
    raw: []const u8,
) !PropagatorBundle {
    var members = std.ArrayList(propagator_mod.TextMapPropagator).empty;
    errdefer members.deinit(allocator);

    var iter = std.mem.splitScalar(u8, raw, ',');
    while (iter.next()) |token_raw| {
        const token = std.mem.trim(u8, token_raw, " \t");
        if (token.len == 0) continue;
        if (std.mem.eql(u8, token, "none")) {
            members.clearRetainingCapacity();
            break;
        }
        if (std.mem.eql(u8, token, "tracecontext")) {
            try members.append(allocator, propagator_mod.trace_context);
        } else if (std.mem.eql(u8, token, "baggage")) {
            try members.append(allocator, propagator_mod.baggage);
        } else if (std.mem.eql(u8, token, "b3")) {
            try members.append(allocator, b3_propagator.single_header);
        } else if (std.mem.eql(u8, token, "b3multi")) {
            try members.append(allocator, b3_propagator.multi_header);
        } else if (std.mem.eql(u8, token, "jaeger")) {
            try members.append(allocator, jaeger_propagator.propagator);
        } else {
            // Unknown token — spec says to ignore, not error. Continue.
        }
    }
    const owned = try members.toOwnedSlice(allocator);
    return .{ .members = owned, .allocator = allocator };
}

test "validate rejects empty endpoint" {
    var cfg: Config = .{};
    cfg.traces.otlp.endpoint = "";
    try std.testing.expectError(error.InvalidEndpoint, cfg.validate());
}

test "applyYamlString parses basic mapping" {
    var cfg: Config = .{};
    defer cfg.deinit(std.testing.allocator);
    const src =
        \\disabled: false
        \\log_level: warn
        \\tracer_provider:
        \\  exporter: otlp
        \\  endpoint: "http://collector:4318"
        \\  protocol: http/protobuf
    ;
    try applyYamlString(&cfg, std.testing.allocator, src);
    try std.testing.expectEqual(@as(@TypeOf(cfg.log_level), .warn), cfg.log_level);
    try std.testing.expectEqual(ExporterKind.otlp_http, cfg.traces.exporter);
    try std.testing.expectEqualStrings("http://collector:4318", cfg.traces.otlp.endpoint);
    try std.testing.expectEqual(Protocol.http_protobuf, cfg.traces.otlp.protocol);
}
