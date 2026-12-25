# Specification Compliance

This document lists every stable OpenTelemetry `MUST`/`REQUIRED` clause
implemented by this library, the source file that satisfies it, and the
test that demonstrates the behaviour. Items still tracking experimental or
optional sections are listed under "Limitations" with a short rationale.

| Spec area                  | Version | Status |
|----------------------------|---------|--------|
| OpenTelemetry Specification| 1.56.0  | implemented |
| OTLP Specification         | 1.10.0  | implemented (HTTP wire format complete; HTTP/HTTPS transport via `std.http.Client` when `-Dotel_use_devnw_tls=true`; HTTP/2 deferred) |
| Semantic Conventions       | 1.40.0  | constants generated |
| Declarative Configuration  | 1.0.0   | YAML subset, env vars, code overrides |

## Trace API

| Requirement                                            | File                              | Test |
|--------------------------------------------------------|-----------------------------------|------|
| TracerProvider.init takes allocator + config            | `src/sdk/trace.zig`               | `test/trace.zig: tracer end-to-end` |
| Tracer.startSpan returns a Span value                  | `src/sdk/trace.zig`               | `test/trace.zig` |
| Span.end(end_unix_nano) finalises the span             | `src/api/trace.zig`               | `test/trace.zig` |
| AlwaysOn / AlwaysOff samplers                          | `src/sdk/trace.zig`               | `test/trace.zig: alwaysOff` |
| ParentBased and TraceIdRatioBased samplers             | `src/sdk/trace.zig`               | unit tests in `src/sdk/trace.zig` |
| Sampling decision attached to SpanContext flags        | `src/sdk/trace.zig: startSpan`    | `test/trace.zig` |
| Status: setStatus(Ok) drops description                | `src/api/trace.zig: setStatus`    | covered by `test/trace.zig` end-to-end |
| Span.recordException records canonical attributes      | `src/api/trace.zig: recordException` | unit-tested via `test {}` block |
| Span.addEvent gated behind build flag                  | `src/api/trace.zig: addEvent`     | compile-time check |
| SimpleSpanProcessor (synchronous on-end export)        | `src/sdk/export.zig: SimpleSpanProcessor` | covered by exporter end-to-end tests |
| Export is never called concurrently for one processor or reader | `src/sdk/serial_export.zig` | `test/serial_export.zig`; an exporter shared by two of them has to synchronize itself |
| BatchSpanProcessor (queued export with worker dispatch) | `src/sdk/export.zig: BatchSpanProcessor` | synchronous-drain default exercised by `test/trace.zig` + `test/otlp.zig`; the off-producer worker variant is gated on `BatchSpanProcessorOptions.async_workers > 0` and DevNW `-Dotel_use_devnw_pool=true`, exercised by `test/batch_async.zig` |

## Propagation

| Requirement                                            | File                                  | Test |
|--------------------------------------------------------|---------------------------------------|------|
| W3C Trace Context inject                               | `src/propagation/trace_context.zig: inject` | `test/trace.zig`, golden `trace-context` |
| W3C Trace Context extract                              | `src/propagation/trace_context.zig: extract` | unit tests in `src/propagation/trace_context.zig` |
| Reject malformed traceparent (typed error)             | same                                  | golden `invalid-traceparent` |
| Reject upper-case version hex                          | same                                  | unit + golden |
| Reject ff version (forwards-incompat)                  | same                                  | unit |
| Reject zero trace/span ids                             | same                                  | unit |
| W3C Baggage inject/extract                             | `src/propagation/baggage.zig`         | `test/baggage.zig` |
| Baggage 180 entries, 4096 bytes, 256-byte key limits   | `src/api/baggage.zig`                 | `src/api/baggage.zig` unit tests |
| Composite propagator                                   | `src/propagation/composite.zig`       | unit tests in same file |

## Metrics API

| Requirement                                            | File                              | Test |
|--------------------------------------------------------|-----------------------------------|------|
| Counter / UpDownCounter / Histogram / Gauge            | `src/api/metrics.zig`             | `test/metrics.zig` |
| Cumulative + delta temporality                         | `src/sdk/metrics.zig`             | `test/metrics.zig: delta vs cumulative` |
| Explicit-bucket histogram                              | `src/sdk/metrics.zig: pointFor`   | `test/metrics.zig: histogram bucket layout` |
| Observable instruments (descriptor)                    | `src/api/metrics.zig`             | descriptor coverage |
| Per-attribute-set point identity                       | `src/sdk/metrics.zig: attributeKey` | implicit in metrics test |

## Logs API

| Requirement                                            | File                              | Test |
|--------------------------------------------------------|-----------------------------------|------|
| LoggerProvider.init takes allocator + config            | `src/sdk/logs.zig`                | `test/logs.zig` |
| Severity enum (24 levels)                               | `src/api/logs.zig`                | `test/logs.zig: severity short text` |
| LogRecord trace/span correlation                        | `src/sdk/logs.zig: correlate`     | `test/logs.zig: logger correlates` |
| Event builder injects `event.name`                      | `src/api/events.zig`              | unit test in same file |

## Resources

| Requirement                                            | File                              | Test |
|--------------------------------------------------------|-----------------------------------|------|
| defaultResource carries telemetry.sdk.* attributes      | `src/sdk/resource.zig`            | `src/sdk/resource.zig` unit tests |
| Resource merge (right-hand wins)                        | `src/sdk/resource.zig: merge`     | unit |
| Env detector reads OTEL_SERVICE_NAME / OTEL_RESOURCE_ATTRIBUTES | `src/sdk/resource.zig: envDetect` | unit |
| Process / OS / Host detectors                           | `src/sdk/resource.zig`            | run-basic example |

## Configuration

| Requirement                                            | File                              | Test |
|--------------------------------------------------------|-----------------------------------|------|
| `OTEL_*` environment variables                          | `src/sdk/config.zig: applyEnvFromMap` | `test/config.zig` |
| `OTEL_CONFIG_FILE` YAML loader (subset)                 | `src/sdk/config.zig: applyYamlString` | unit test in same file |
| Precedence: code &gt; YAML &gt; env &gt; defaults       | `src/sdk/config.zig: resolve`     | covered by env + code-overrides test |
| Validation fails closed                                 | `src/sdk/config.zig: validate`    | `test/config.zig: validate rejects empty endpoint` |

### Configuration settings and their effect

What `initFromConfig` does with each resolved setting. Tests are in
`test/config_applied.zig` unless noted.

| Setting | `Config` field | Effect |
|---------|----------------|--------|
| `OTEL_SDK_DISABLED` | `disabled` | All three providers hand out no-op handles |
| `OTEL_LOG_LEVEL` | `log_level` | **None.** The SDK has no diagnostics logger; its warnings use `std.log`, scope `otel` |
| `OTEL_TRACES_SAMPLER` | `traces.sampler` | All standard samplers except `jaeger_remote` and `xray`. Default `always_on`, where the specification says `parentbased_always_on`. Unknown names are reported and ignored |
| `OTEL_TRACES_SAMPLER_ARG` | `traces.sampler_arg` | Ratio of the two ratio samplers. An invalid value is reported and treated as not set; in YAML or code, a value that is not a number from 0 to 1 fails with `error.InvalidConfig` |
| `OTEL_SERVICE_NAME` | `service_name` | `service.name` in the resource of all signals; `unknown_service` when nothing sets it. Order: `service_name` in code, `service.name` in the attributes from code, YAML, `OTEL_SERVICE_NAME`, `OTEL_RESOURCE_ATTRIBUTES` |
| `OTEL_RESOURCE_ATTRIBUTES` | `resource_attributes` | Resource of all signals, percent-decoded; discarded as a whole when malformed. Attributes from code are merged in by key and taken literally |
| `OTEL_PROPAGATORS` | `propagator`, `propagator_list` | Used by `propagatorBundleFromConfig`; providers install no propagator |
| `OTEL_{TRACES,METRICS,LOGS}_EXPORTER` | `*.exporter` | Selects the exporter. Default `console`, where the specification says `otlp`; metrics are exported only when an exporter was chosen. `otlp` sends with `-Dotel_use_devnw_tls=true`; `otlp_grpc` built from configuration **does not send** |
| `OTEL_EXPORTER_OTLP_ENDPOINT` and per-signal endpoints | `*.otlp.endpoint` | Base URL; the signal path is always appended |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `*.otlp.protocol` | `http/protobuf` and `http/json`. `grpc` is **not supported** here: a warning is logged and `http/protobuf` is sent. The `http/json` body for **traces is not valid OTLP** and has no resource; use `http/protobuf` |
| `OTEL_EXPORTER_OTLP_HEADERS` | `*.otlp.headers` | Sent with OTLP/HTTP |
| `OTEL_EXPORTER_OTLP_TIMEOUT` | `*.otlp.timeout_ms` | Limits each OTLP/HTTP export with its retries and the pauses between them, from name lookup to response; zero means the default (`src/exporters/otlp_http/deadline.zig`). Single-threaded builds cannot enforce it, so exporters built from configuration do not send there. A custom HTTP transport is passed the time left |
| (code only) | `*.otlp.compression` | gzip for OTLP/HTTP (`test/otlp_compression.zig`) |
| `OTEL_BSP_MAX_QUEUE_SIZE`, `OTEL_BSP_MAX_EXPORT_BATCH_SIZE` | `bsp` | Applied. Zero means the default; a batch larger than the queue is reduced to it |
| `OTEL_BSP_SCHEDULE_DELAY` | `bsp.schedule_delay_ms` | Only with `-Dotel_use_devnw_pool=true`. Other builds export when a batch is full, on `forceFlush` and on `deinit` |
| `OTEL_BSP_EXPORT_TIMEOUT` | `bsp.export_timeout_ms` | **Not enforced** |
| `OTEL_METRIC_EXPORT_INTERVAL` | `metric_reader.export_interval_ms` | Interval of the metric reader; YAML `meter_provider.interval` sets the same value |
| `OTEL_METRIC_EXPORT_TIMEOUT` | `metric_reader.export_timeout_ms` | **Not enforced** by the built-in exporters |
| `file_format` (YAML) | `file_format` | Must not be empty; otherwise informational |

Settings in the `Config` passed to `resolve` win over YAML, which wins over the
environment. `resolve` cannot tell a value that equals its default from one
left out, so such a value needs an entry in `Config.explicit`
(`test/config_precedence.zig`).

After `OTEL_EXPORTER_OTLP_TIMEOUT` the export fails and its connection is
closed. Only a lookup of the host name cannot be interrupted: its thread stays
until the system gives up. An exporter with 16 such threads warns once, and
drops telemetry without trying to send it until one of them ends. The limit is
separate for each exporter, so a broken trace endpoint does not stop logs.

An OTLP/HTTP export whose connection ends without an answer is sent again, also
when that happens within a TLS record. A connection that is cut during the TLS
handshake is not tried again: the standard library reports it like any other
failure of the handshake, such as an invalid certificate.

`forceFlush(timeout_ms)` limits all exports of a provider together and returns
the error of one that failed. Shutdown takes up to 5 seconds, including an
export already running, and does not repeat one that timed out; the metric
reader gives its last export another 5 seconds after a running one. What could
not be exported is dropped with one warning (`test/time_limits.zig`,
`test/periodic_metric_reader.zig`). These limits hold for OTLP/HTTP. Shutdown
waits for other exporters, also for OTLP/gRPC, which only skips retries that no
longer fit: as long as a thread is exporting, it uses the spans, the processor
and the exporter, so none of them is freed, and shutdown takes longer than the
limit. Spans that end during shutdown are dropped and do not prolong it.
`deinit` waits for every thread in the `BatchSpanProcessor`, but cannot see one
that comes later, so the program must end no spans during or after it. An
exporter must not call `deinit`: it would wait for itself. `shutdown` of its
own processor or metric reader is ignored with a warning. An exporter that two
of them share is called by both at once and has to synchronize itself.

Nor may an exporter wait for another thread that ends spans, logs or calls
`forceFlush` or `shutdown`, because that waits for the exporter. The thread
gives up at its time limit, or after 5 seconds if it has none: a simple
processor then counts the item as lost, a batch processor keeps it queued. Only
`shutdown` waits until the exporter returns. Threads get their turns in order
of arrival (`src/internal/turn_lock.zig`, `test/serial_export.zig`).

After `fork`, a simple processor works in the child although another thread of
the parent was exporting. The batch processor and the metric reader do not:
their threads and locks are not carried over, so create the providers in the
child. An allocator with locks of its own, such as `std.heap.smp_allocator`,
can also hang the child if another thread was allocating during the `fork`;
`std.heap.page_allocator` has none.

A simple processor exports in the call that ends the span or logs the record.
A failure is counted there, returned by the next `forceFlush`, and named in one
warning at shutdown, not logged one by one (`test/lost_telemetry.zig`). An
export that gave up its retries for lack of time returns `error.Timeout`.

Not read at all: attribute, span, event, link and log record limits
(`OTEL_ATTRIBUTE_*`, `OTEL_SPAN_*`, `OTEL_EVENT_*`, `OTEL_LINK_*`,
`OTEL_LOGRECORD_*`; attribute sets are fixed at 128 entries), `OTEL_BLRP_*`
(log records are exported one by one), `OTEL_METRICS_EXEMPLAR_FILTER`,
`OTEL_EXPORTER_OTLP_COMPRESSION`, `OTEL_EXPORTER_OTLP_INSECURE`, client
certificates, and the per-signal protocol, header, timeout and compression
variables.

## OTLP Export

| Requirement                                            | File                                 | Test |
|--------------------------------------------------------|--------------------------------------|------|
| HTTP endpoint default `http://localhost:4318`          | `src/sdk/config.zig: OtlpConfig`     | unit |
| gRPC endpoint default `http://localhost:4317`          | same                                 | unit |
| Paths `/v1/traces`, `/v1/metrics`, `/v1/logs`          | `src/exporters/otlp_http.zig`        | code review |
| ~~`/v1development/profiles`~~ — **NOT IMPLEMENTED** (upstream proto is `/v1development/`, unstable; tracked as Won't Do under issue #25) | n/a | n/a |
| Timeout 10 s default                                   | `src/sdk/config.zig: OtlpConfig`     | unit |
| Retry backoff 100 ms initial, x2, max 5 s, max 30 s, full jitter | `src/sdk/export.zig: nextBackoff` | unit + `test/otlp.zig: retries on 503` |
| Status 207 returns `error.PartialSuccess`              | `src/exporters/otlp_http.zig`        | `test/otlp.zig: PartialSuccess on 207` |
| `partial_success` in an accepted OTLP/HTTP response: rejected items are counted and reported, and not sent again | `src/exporters/otlp_http/partial_success.zig` | unit + `test/lost_telemetry.zig` |
| HTTPS TLS validation on by default                     | always-on (no skip knob — see GAP-SEC-H-4); `std.http.Client` validates against the system CA bundle | doc |
| HTTP/HTTPS transport (real client, not just vtable)    | `src/exporters/otlp_http.zig: httpTransportImpl` (uses `std.http.Client` + `std.crypto.tls`) | `test/tls_loopback.zig: round-trips a span` (gated on `-Dotel_use_devnw_tls=true`) |
| Protobuf wire encoder for spans                        | `src/exporters/otlp_http.zig: encodeSpansProto` | unit |
| JSON wire encoder for spans                            | `src/exporters/otlp_http.zig: encodeSpansJson`  | unit |
| Protobuf wire encoder for metrics (`ExportMetricsServiceRequest`) | `src/exporters/otlp_http.zig: encodeMetricsProto` | `test/otlp_metrics.zig: golden field-tags + retry` |
| JSON wire encoder for metrics (routes through `../json` when on) | `src/exporters/otlp_http.zig: encodeMetricsJson` | `test/otlp_metrics.zig: JSON protocol via /v1/metrics` |
| OTLP/HTTP `/v1/metrics` POST                           | `src/exporters/otlp_http.zig: metricExporter`   | `test/otlp_metrics.zig: posts to /v1/metrics` + `test/remote_otlp.zig: HTTPS live metric export` |
| OTLP/gRPC `MetricsService/Export`                      | `src/exporters/otlp_grpc.zig: metricExporter` (routes `/opentelemetry.proto.collector.metrics.v1.MetricsService/Export`) | shares `test/grpc_loopback.zig` retry/backoff harness |
| gRPC unary 5-byte length prefix                        | `src/exporters/otlp_grpc.zig: frame` | `test/otlp.zig: gRPC frame prefix` |
| OTLP/gRPC unary transport (real client)                | `src/exporters/otlp_grpc.zig: unaryExport` (uses DevNW `grpc-zig`) | `test/grpc_loopback.zig: round-trips a span` (gated on `-Dotel_use_devnw_grpc=true`) |

## Security

| Requirement                                            | File                              | Test |
|--------------------------------------------------------|-----------------------------------|------|
| Redaction of password/secret/token/api.key/authorization/credential | `src/internal/redact.zig` | `test/security.zig` |
| Case-insensitive matching                              | `src/internal/redact.zig: isSensitive` | `test/security.zig: case-insensitive` |
| Max 128 attributes                                     | `src/internal/attributes.zig`     | `src/internal/attributes.zig` unit |
| Max 256-byte attribute keys                            | `src/internal/attributes.zig`     | unit |
| Max 4096-byte string values                            | `src/internal/attributes.zig`     | `test/security.zig: caps strings` |
| HTTPS scheme validation in OTLP exporter               | `src/exporters/otlp_http.zig`     | `test/security.zig: rejects ftp` |

## Limitations &amp; deferred work

- **HTTP/HTTPS transport**: `OtlpHttpExporter` ships with a vtable seam
  for tests. The real HTTP/HTTPS client (powered by `std.http.Client`
  with built-in `std.crypto.tls`) is wired behind
  `-Dotel_use_devnw_tls=true`; the flag's name is preserved from the
  pre-pivot Phase 6 plan but its semantics are now "switch the
  transport from the `UnsupportedTransport` stub to the real
  `std.http.Client` path". Without the flag (or without an `Io` plumbed
  into the exporter), `httpTransport` returns
  `error.UnsupportedTransport` so misconfigurations remain loud. See
  `docs/DEPENDENCIES.md` (TLS row) for the rationale and `test/tls_loopback.zig`
  for the round-trip acceptance test.
- **HTTP/2 + gRPC transport**: `OtlpGrpcExporter` ships with both the
  framing primitives (`frame()`) and a real unary transport powered by
  DevNW `grpc-zig` (HTTP/2 + h2c) behind `-Dotel_use_devnw_grpc=true`.
  Without the flag (or without an `Io` plumbed into the exporter),
  `expSpans` returns `error.UnsupportedTransport`. The pin includes a
  one-line patch to grpc-zig's `transport.zig::ioWrite` that fixes a
  Zig-0.16 stdlib underflow when the additional-buffers slice is empty
  — see `docs/DEPENDENCIES.md` (gRPC row) for the full rationale and
  `test/grpc_loopback.zig` for the round-trip acceptance test.
- **YAML parser**: covers the OTel declarative-config 1.0.0 mappings
  required by `tracer_provider`, `meter_provider`, `logger_provider`, and
  the top-level scalars (`disabled`, `log_level`, `file_format`). Anchors,
  multi-document streams, and complex flow nodes are not supported.
- **Profiles**: **NOT IMPLEMENTED.** The upstream OTLP profiles proto is
  still under `opentelemetry/proto/profiles/v1development/` (unstable —
  not part of the stable proto v1 spec). This repo ships only an inert
  API stub: with or without `-Dotel_profiles=true`, every emit returns
  `error.UnsupportedTransport` and there is no encoder, no HTTP path,
  and no gRPC path. Tracking under
  [GAP-OTLP-PROFILES-EXPORT (#25)](https://gitlab.com/devnw/zig/otel/-/issues/25)
  — recorded **Won't Do** on 2026-04-27 until the upstream proto reaches
  `v1`; will revisit when the spec stabilizes.

## Bench

The bench harnesses are out-of-spec engineering tooling, not normative
behavior, but listed here for completeness. The level-6 OTLP/HTTP
integration bench (`benchmarks/integration/main.zig`) drives the real
exporter against a self-contained, in-tree threaded HTTP discard server
(`benchmarks/integration/loopback_server.zig`, Linux-only, no
third-party dependency); see `docs/DEPENDENCIES.md` for the dependency
declaration. Run `bench-loopback-test` with `-Dtsan=true` for
thread-sanitizer coverage of the loopback server. Do not measure with that
option: it also changes the bench programs, the static library, the CLI and
the examples, because they use the same module as the tests.

`zig build test -Dtsan=true` skips the tests of the batch processor with the
thread pool. Add `-Dotel_use_devnw_pool=true` to run them.
