# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.33] - 2026-12-23

### Added

- `sdk.config.resolveWithEnvMap` and `sdk.resource.envMapDetector` take the
  environment from the caller, for programs where the SDK cannot read it
  itself (ENG-8119).
- `sdk.config.SamplerKind` with `parentbased_always_off` and
  `parentbased_traceidratio`, `Config.propagator_list`,
  `Config.effectiveMetricReader`, `MetricProviderConfig.exporter_configured`
  and `sdk.resource.fromSettings` (ENG-8138).
- `Config.explicit` is a set of settings in code that win over the environment
  and YAML although they equal their default (ENG-8138).
- `MetricReaderConfig.interval_configured`, set when an export interval was
  configured, and `PeriodicMetricReader.stack_size` for the reader's thread
  (ENG-8138).
- `OtlpHttpExporter.rejected_items` counts what the collector rejected in an
  export that it accepted (`partial_success`). The export returns
  `.partial_success`, and a warning at shutdown names the number (ENG-8138).
- `failures` in `SimpleSpanProcessor` and `SimpleLogProcessor` counts failed
  exports (ENG-8138).

### Changed

These settings used to be parsed and then ignored. Programs that set them,
and build their providers with `initFromConfig`, will see a difference
(ENG-8138). Programs that configure nothing export what they did before, with
one more resource attribute, `service.name`.

- The resource of every provider has a `service.name`. Without a configured
  name it is `unknown_service`, as the specification requires. This includes
  `sdk.resource.defaultResource` and providers built with `init`.
- The configured sampler and its argument decide which spans are exported.
  Before, every span was.
- The service name and resource attributes are part of the resource of
  traces, metrics and logs. `Config.service_name` is taken from `service.name`
  in the resource attributes when nothing else sets it.
- When a metrics exporter is configured, `MeterProvider.initFromConfig`
  exports metrics at the configured interval from a thread of its own, and
  once more on `deinit`. Before, it exported none. The allocator has to be
  thread-safe. Programs that attached their own reader to
  `config.default_exporter` should remove it to avoid exporting twice.
- `OTEL_*_EXPORTER=otlp` sends over HTTP in builds with
  `-Dotel_use_devnw_tls=true`. Before, exporters built from configuration
  refused to send in every build. Exports are synchronous, so an unresponsive
  collector can delay a log record, flush or `deinit` by up to
  `OTEL_EXPORTER_OTLP_TIMEOUT` (default 10 seconds) per export.
- OTLP/HTTP exports end after `OtlpConfig.timeout_ms`, also for exporters set
  up in code. Attempts that follow a failure, and the pauses before them,
  count towards it, and a custom transport is passed the time that is left.
  The request runs on its own thread and on an `Io` of the SDK;
  `OtlpHttpExporter.io` only enables sending. Single-threaded builds have no
  time limit, and exporters built from configuration do not send there.
- If the lookup of a host name outlasts the timeout, its thread stays until
  the system gives up. With 16 of them, an exporter warns once and drops
  telemetry until one ends. Other exporters are not affected.
- `OtlpHttpExporter.deinit` now releases memory and has to be called.
- `forceFlush(timeout_ms)` limits all exports of a provider together. When the
  time is up it returns `error.ExportTimeout`, also in builds without
  `-Dotel_use_devnw_pool`, and the spans it did not reach stay queued. A
  timeout of 0 therefore exports nothing.
- `forceFlush` returns the error of an export that failed. Before, it reported
  success. The other batches, processors and readers still have their turn,
  except that nothing more is sent after a timeout. The simple processors
  return the latest error since the previous `forceFlush`, and log one warning
  with the number of lost spans or log records at shutdown.
- Shutting down a tracer provider takes up to 5 seconds, which includes an
  export that is already running, on any thread. It does not try again after
  an export that timed out. What is left is dropped and counted in
  `BatchSpanProcessor.dropped`, and a warning names the number of spans. The
  metric reader gives a running export 5 seconds, and then as much to its last
  one. An exporter written by users has to observe the limit itself; shutdown
  waits for it without a limit, because it still uses the spans.
- `BatchSpanProcessor` returns `error.ShutdownInProgress` from a `forceFlush`
  that comes while its shutdown is still exporting, also when that exports
  its last batch (ENG-8204).
- An OTLP export that gives up its retries because its time is over returns
  `error.Timeout`. `error.RetryExhausted` is left for exports that used up
  their attempts or were refused. As nothing more is sent after a timeout, a
  very short `OTEL_EXPORTER_OTLP_TIMEOUT` can cost the whole queue at shutdown:
  one 503 is enough if the pause before the retry does not fit into it.
- `BatchSpanProcessor` drops spans that end after its shutdown. `dropped` also
  counts the spans of failed exports.
- An OTLP/HTTP export is tried again when the connection ends without an
  answer, as the specification asks. The collector may then get it twice.
  This includes a TLS connection that is cut within a record, but not one that
  is cut during the handshake, which cannot be told from other failures there
  (ENG-8204).
- Of an OTLP/HTTP response, the SDK reads only the first 1024 bytes, or 64 KiB
  of JSON, does not ask for compression and closes the connection. A response with a status but
  an incomplete body or an unknown content encoding counts by its status.
- The simple processors export one item at a time. Threads that end spans or
  log wait for each other in order of arrival, within their time limit, or
  for 5 seconds if they have none (`serial.turns.wait_ms`). The item is then
  dropped and counted in `failures`. `forceFlush` waits for the exports that
  began before it, and shutdown gives them up to 5 seconds (ENG-8277).
- Taking turns has a price when several threads end spans at the same moment
  and the exporter returns at once, because each turn wakes a thread. On a
  heavily loaded machine with 32 processors, a `SimpleSpanProcessor` passed
  about 25,000 to 90,000 spans per second from 4 or 16 threads, and 0.7 to 2.5
  million from one. Without turns it had been 1.6 million from 4 threads and 3
  million from 16, but with overlapping calls. Spinning before the wait did not
  help. Use the `BatchSpanProcessor` in programs that end many spans
  (ENG-8277).
- An exporter must not wait for a thread that ends spans, logs or calls
  `forceFlush` or `shutdown`: that thread waits for the exporter, until the
  limits above, or in `shutdown` until the exporter returns (ENG-8277).
- An exporter shared by two processors or readers is called by both at once and
  has to synchronize itself; each of them takes turns only for its own calls
  (ENG-8277).
- `PeriodicMetricReader.forceFlush` returns `error.ReaderShutDown` after
  `shutdown`. Before, it called the exporter that had been shut down
  (ENG-8277).
- Spans and log records that an exporter produces itself are not exported by
  the simple processors, which count them in `serial.suppressed` and name the
  number in a warning at shutdown. In a
  `BatchSpanProcessor` they wait for the next export. `forceFlush` returns
  `error.CalledByExporter` when an exporter calls it, and a shutdown called by
  the exporter of the processor or metric reader is ignored with a warning
  (ENG-8277).
- `forceFlush` of a `BatchSpanProcessor` exports the spans that were queued
  when it was called, not those added later. An exporter that ended a span in
  each export kept it going until its limit (ENG-8277).
- Every field of the `Config` passed to `resolve` that differs from its
  default overrides the environment and YAML. Before, the metric and log
  endpoints, protocol, headers, timeouts, batch settings, propagator and log
  level were left out.
- Resource attributes from code are merged by key into those of the
  environment, instead of replacing them, and are not percent-decoded.
- `OTEL_EXPORTER_OTLP_PROTOCOL=grpc` with an `otlp` exporter logs a warning
  that `http/protobuf` is sent.
- A `sampler_arg` in YAML that is not a number fails with
  `error.InvalidConfig`; quoted numbers are accepted.
- An invalid `OTEL_TRACES_SAMPLER_ARG` is reported and ignored, as the
  specification requires, instead of failing `resolve`.
- `parentbased_always_off` and `parentbased_traceidratio` are no longer
  treated as `parent_based` and `traceidratio`.

### Fixed

- `SimpleSpanProcessor` and `SimpleLogProcessor` called their exporter from
  several threads at once, and so did a `PeriodicMetricReader` without a
  running thread. An exporter that ended a span or logged called itself
  without end, or waited for itself in a `BatchSpanProcessor` (ENG-8277).
- `OtlpHttpExporter.exportSignal` leaked the body of the response unless its
  allocator was an arena (ENG-8204).
- `-Dtsan=true` now checks something in Debug builds on x86_64, where Zig's own
  backend ignored it. It covers every test program, a program with a deliberate
  race fails the run when the sanitizer is blind, and targets on which it
  cannot work are refused (ENG-8173).
- A collector that broke off or corrupted the body of its response crashed the
  program in builds with `-Dotel_use_devnw_tls=true` (ENG-8138).
- A `BatchSpanProcessor` could be freed while a thread that had just ended a
  span was still in it (ENG-8138).
- OTLP/HTTP waited for the body of a 204 response, took an interim response
  such as 103 for the answer, and did not read an answer that came before the
  request was complete (ENG-8138).
- A `BatchSpanProcessor` of the caller could use the spans of its provider
  after the provider was gone (ENG-8138).
- Exporters built by `sdk.exporter_factory` copy the endpoint and headers.
  Freeing the `Config` before the provider was a use after free (ENG-8138).
- `OTEL_BSP_MAX_EXPORT_BATCH_SIZE=0` no longer hangs `forceFlush` (ENG-8138).
- Building a provider no longer leaks when an allocation fails (ENG-8138).
- `PeriodicMetricReader.start` can be repeated after it failed (ENG-8138).
- `TracerProvider.deinit` no longer returns queued spans to a pool that was
  already freed (ENG-8138).
- Creating metric instruments while another thread collects is safe
  (ENG-8138).
- A propagator list in `OTEL_PROPAGATORS` is kept in `Config`; without the
  environment map, `propagatorBundleFromConfig` fell back to the default pair
  (ENG-8138).
- The YAML loader behind `-Dotel_use_devnw_config=true` reads `service_name`,
  `sampler` and `sampler_arg` like the built-in one (ENG-8138).
- `sdk.config.resolve`, and with it `observability_init.Otel.init` in
  consumers, compiles again on Linux and macOS, with and without libc. It
  used `Environ.Block.global`, which Zig 0.16 has only on Windows and on WASI
  without libc. Where the environment cannot be read it returns
  `error.EnvironmentUnavailable` (ENG-8119).
- `Context.withBaggage` takes `*const Baggage`, like `withBaggageRef`. The
  version taking a value never compiled on Zig 0.16; it kept one copy per
  thread, so a second call changed the first Context (ENG-8119).
- `OTEL_*` variables set to an empty value count as unset. An empty
  `OTEL_CONFIG_FILE` or endpoint made `sdk.config.resolve` fail, and an empty
  exporter disabled export (ENG-8119).
- `OTEL_RESOURCE_ATTRIBUTES` is percent-decoded. A malformed list, including
  one with an entry without `=`, is reported and discarded as a whole
  (ENG-8119).
- Environment entries without a name or without `=` are skipped instead of
  causing a panic (ENG-8119).
- An `OTEL_CONFIG_FILE` of exactly 1 MiB, the documented limit, is accepted
  (ENG-8119).
- These public functions no longer compiled on Zig 0.16 and no test called
  them: reading `OTEL_CONFIG_FILE`, `sdk.resource.envDetector`,
  `instrumentation.runtime.refresh` and `Snapshot.capture`, and, on Windows, `sdk.resource.hostDetector` and the
  stdout exporter without libc (ENG-8119).
- `sdk.resource.envDetector` gives `OTEL_SERVICE_NAME` precedence over
  `service.name` in `OTEL_RESOURCE_ATTRIBUTES`, as the spec requires.
- `sdk.resource.processDetector` reports the process ID through libc on macOS
  and the Windows API on Windows instead of issuing a Linux system call.
- `sdk.trace.TraceIdRatio.init(1.0)` no longer panics.
- The `test` blocks inside `src/` below the first namespace level now run as
  part of `zig build test`, and every public declaration is compiled there.
- `otel.version` and `telemetry.sdk.version` report the package version; they
  had stayed at 0.1.30.
- On Windows, timestamps are no longer 0, the wait between export retries
  really happens, and trace and span IDs no longer repeat between processes.
  Programs there now import `bcrypt.dll` for `BCryptGenRandom`. C programs that
  link a Zig static library built with this package must add `-lbcrypt`, or
  fail with "undefined symbol: BCryptGenRandom" (ENG-8142).
- Timestamps are no longer 0 on the BSDs and visionOS, nor on WASI, where
  waits and ID seeds now work too. Systems without a clock or random source,
  such as freestanding and UEFI, need their own `Clock` and `IdGenerator`
  (ENG-8142).
- If the system random source fails, ID seeds mix the time, process ID, a
  stack address and a counter, and a warning is logged once. Before, the
  process ID was never included, and on Linux with libc a failed `getrandom`
  passed for success, leaving the seed undefined (ENG-8142).
- Threads that share a tracer provider no longer create duplicate trace and
  span IDs, and exporters that share a backoff generator no longer race on it.
  `internal.id.Random` now mixes an atomic counter (one behind a lock on
  32-bit systems) instead of advancing `std.Random.DefaultPrng`. So
  `Random.init(seed)` stays reproducible but gives other IDs than before, the
  field `Random.prng` is gone, and the field `prng` of `OtlpHttpExporter` and
  `OtlpGrpcExporter` is an `internal.id.Random`; its `random()` still returns
  a `std.Random` (ENG-8165).
- Parent and child no longer create the same IDs after `fork` on Linux, macOS
  and the BSDs. Restored snapshots of a virtual machine and Cygwin's `fork` on
  Windows still repeat them. So does, on macOS and the BSDs, a process that
  gets the process ID of an ancestor again when no process between the two
  created an ID (ENG-8165).

## [0.1.32] - 2026-12-21

### Changed

- Align slog v0.1.17, json v0.1.23, yaml v0.1.12, config v0.1.20, metrics v0.1.11, tls v0.1.31, thread-pool v0.2.12 for Geode (SONNY-6477).

### Security

- H-7 (#80) blocked operator-pending; rotation deadline 2026-05-03.
  Code side already closed (`43330db`); the audit script
  (`scripts/audit_ci_logs.sh`) was smoke-checked 2026-04-27 (evidence:
  `docs/audit/h7-audit-evidence-2026-04-27.txt`) and the runbook
  (`docs/runbooks/h7-token-rotation.md`) hardened with a prominent
  "run audit before rotating" warning. Five-step operator unblock
  checklist tracked in `docs/SECURITY_GAP_ANALYSIS.md` §2.1.
- **File JSONL exporter no longer follows symlinks (NEW-M-2, gitlab
  #140, CONFIDENTIAL).** `src/exporters/file.zig::FileJsonl.open` was
  delegating to `std.Io.Dir.createFile`, which on Zig 0.16.0 follows
  symlinks unconditionally — `lib/std/Io/Dir.zig:586`
  `CreateFileOptions` has no `follow_symlinks` field at all (compare
  `OpenFileOptions:551` which does expose the toggle). An attacker with
  write access to the exporter's trusted base dir could plant
  `spans.jsonl -> /etc/cron.d/x` and have the exporter clobber the
  target. CWE-59 / OWASP A01:2021. Fix: `open()` now first attempts
  `Dir.openFile(.{ .follow_symlinks = false, .mode = .write_only })`;
  on `error.SymLinkLoop` (POSIX `ELOOP` from `O_NOFOLLOW`) the open is
  refused. On `error.FileNotFound` the call falls through to
  `Dir.createFile(.{ .exclusive = true })`, so even a TOCTOU symlink
  plant between the existence check and the create call is rejected
  atomically (`O_CREAT | O_EXCL` returns `error.PathAlreadyExists`
  against any existing entry, including a symlink). Three regression
  tests in `test/file_exporter_symlink.zig` cover the symlink refusal
  (with sentinel-bytes-preserved assertion), the fresh-create path,
  and the existing-regular-file restart path.
- M-3 (#84) recorded Won't Do — DevNW upstream signing tracked OOB.
- **Proto + semconv manifest provenance gate now anchors the actual
  upstream sources (NEW-H-1, gitlab #134, CONFIDENTIAL).** The previous
  state of `docs/proto-manifest.txt` and `docs/semconv-manifest.txt`
  hashed only the `LICENSE` file in each `third_party/<pin>/`
  directory — a structural facade that did not anchor any of the
  `.proto` / YAML model bytes the hand-rolled `src/generated/otlp.zig`
  encoder and `src/generated/semconv.zig` constants were derived from.
  CWE-345 (Insufficient Verification of Authenticity).
  Path A taken (vendor real upstream sources): the relevant subset of
  `opentelemetry-proto v1.10.0` (16 files: 10 `.proto` + 3
  `_http.yaml` Google-API HTTP gateway annotations + 1 README + 1
  LICENSE + 1 collector README) and the entire `model/` directory of
  `semantic-conventions v1.40.0` (244 model files + LICENSE) are now
  vendored in-tree. The shared manifest engine
  (`tools/manifest.zig`) walks every regular file, sorts by POSIX
  path, and emits a SHA-256 line per file; the new
  `requireSpecPayload` invariant fails loud (exit 2 with a clear
  diagnostic) if the upstream tree contains nothing but LICENSE.
  Generators expose `--emit` (default) and `--verify` modes; the
  build wires `zig build verify-proto-manifest`,
  `zig build verify-semconv-manifest`, and the `verify-manifests`
  aggregator. `make verify-manifests` is the CI hook (now part of
  `make ci`). Five new regression tests in
  `test/manifest_provenance.zig` pin the structural assertion that a
  LICENSE-only state must fail and that the vendored canonical files
  (e.g. `opentelemetry/proto/trace/v1/trace.proto`,
  `model/version.properties`) are present.

### Notes

- **GAP-GRPC-STATUS-PROPAGATION (#32) marked Blocked — upstream
  `grpc_zig` client doesn't expose HTTP/2 trailers.** The pinned
  `gitlab.com/devnw/zig/grpc-zig` client at
  `zig-pkg/grpc_zig-0.1.0-7FnvpLrAAQAMxd1Mf0GfWePI0Ijw1vX-ZsEc6RCsIsq6/src/client.zig:43-64`
  declares `pub fn call(...) ![]u8` and returns only the response
  bytes — HTTP/2 trailers carrying `grpc-status`, `grpc-message`,
  and `Retry-After` are not surfaced. Without trailer access, OTLP
  retry classification cannot use spec-mandated gRPC status codes
  (`RESOURCE_EXHAUSTED`, `UNAVAILABLE`, `DEADLINE_EXCEEDED`); the
  consumer-side stub-out is documented at
  `src/exporters/otlp_grpc.zig:291-295`. The fix has to land in
  upstream `grpc_zig` first — extend the client API to expose
  trailers — then this repo can consume it. Operator unblock
  checklist (file upstream issue, land upstream change, bump pin,
  wire in `unaryExport`, regression tests, close #32) tracked in
  `docs/runbooks/upstream-asks.md` (new file). Row in
  `docs/GAP_ANALYSIS.md` flipped from `Partial` →
  `Blocked (upstream-grpc_zig)`. `docs/DEPENDENCIES.md` gRPC client
  row also notes the outstanding upstream ask.
- **GAP-OTLP-PROFILES-EXPORT (#25) recorded Won't Do — upstream proto
  is unstable (`/v1development/`).** The OTLP profiles proto remains
  under `opentelemetry/proto/profiles/v1development/` in the vendored
  `third_party/opentelemetry-proto-v1.10.0/`; it has not been promoted
  to `v1`. Implementing the experimental wire format now would create
  churn when the spec stabilizes. README.md and docs/SPEC_COMPLIANCE.md
  now state Profiles is NOT IMPLEMENTED; the inert
  `error.UnsupportedTransport` stub at `src/api/profiles.zig` is left
  in place as forward-compatibility insurance. Re-open trigger: when
  upstream promotes the proto package to `opentelemetry.proto.profiles.v1`.
  Row moved from `docs/GAP_ANALYSIS.md` to
  `docs/GAP_ANALYSIS_RESOLVED.md` (Won't Do section, 2026-04-27).

### Refactor

- **OTLP/HTTP exporter split into a module tree.** `src/exporters/otlp_http.zig`
  was a 1407-LOC single file mixing transport dispatch, retry
  classifier, header validation, and three encoder families (proto,
  JSON-stdlib, JSON-DevNW) per signal. It is now a thin facade
  re-exporting from `src/exporters/otlp_http/`:
  `exporter.zig`, `transport.zig`, `headers.zig`, `encode_proto.zig`,
  `encode_proto_devnw.zig`, `encode_json.zig`, `spans.zig`,
  `metrics.zig`. Largest module is 582 LOC; facade is 85 LOC.
  Wire-parity, multi-scope grouping, and security tests are
  unchanged. The duplicated retry/dispatch loops in `expSpans` and
  `expMetrics` collapsed into a shared `OtlpHttpExporter.exportSignal`
  helper, and the magic 1024-byte response stash is now
  `transport.last_response_body_capacity`. The HTTP retry rules live
  in `transport.retryClassifyHttp` (success / partial / retryable /
  fatal) so OTEL-Q-NEW-C (#164, 408/425) can land at one site.
  (OTEL-Q-001, gitlab #149)
- **`Transport` is now a tagged union.** Pre-refactor the export loop
  routed between the in-house transport and test-injected fakes by
  comparing function pointers (`self.transport == httpTransport`) at
  `otlp_http.zig:303-306, 372-375`. LTO/inlining or wrapping the fn
  in a closure would have silently broken the production path. The
  field is now `Transport = union(enum) { stdlib_io, custom: CustomFn }`
  and dispatch is an exhaustive `switch (self.transport)`. Tests
  inject fakes as `.{ .custom = fakeTransport }`. (OTEL-Q-NEW-A,
  gitlab #163)

### Performance

- **JSON encoders use `toOwnedSlice` instead of redundant `arena.dupe`
  (PR-10, gitlab #144).** `json_codec.spanToJson` /
  `metricToJson` / `logToJson` were ending each call with
  `try arena.dupe(u8, buf.items)`, double-copying the entire
  serialized payload right before returning. They now
  `try buf.toOwnedSlice(arena)`, transferring the buffer's
  ownership in O(1) for the common arena `remap` case (and falling
  back to a single alloc + memcpy + free, never two). The defunct
  `defer buf.deinit(arena)` lines are dropped too — the caller's
  arena owns the lifetime. Wire-parity tests still byte-identical.

- **OTLP/gRPC endpoint parsed once at `init` (PR-9, gitlab #143).**
  `OtlpGrpcExporter.checkExportPreconditions`, `expSpans`, and
  `expMetrics` were each calling `parseGrpcEndpoint(self.config.endpoint)`
  on every export — three reparses per call before the gRPC client
  even sees a byte. The endpoint is immutable for the exporter's
  lifetime; it is now parsed once at `init` and cached on
  `OtlpGrpcExporter.parsed_endpoint`. Side effect: malformed
  endpoints fail at construction time instead of at first export
  (callers see `error.InvalidEndpoint` from
  `OtlpGrpcExporter.init`). Pinned by 5 regression tests in
  `test/otlp_grpc_endpoint_cache.zig` including a "post-init mutation
  of `config.endpoint` does not affect dispatch" assertion.

- **Single `clock.now()` per metric record (PR-8, gitlab #141).**
  `counterAdd` / `udcAdd` / `histRecord` / `gaugeSet` in
  `src/sdk/metrics.zig` were calling `provider.clock.now()` twice per
  record — once before the lock to feed `pointIndexFor`, then again
  to stamp `pt.last_unix_nano`. The second call is now elided; the
  pre-lock timestamp is reused for both purposes. SLO gate clean
  (Rule 3 attr_put_update p99=28.97 ns/op; Rule 4 counter_add
  allocs/op=0.00150).

- **OTLP encoder is now O(N) on nested submessages.**
  `Writer.commitSubMessage` (`src/generated/otlp.zig`) used to
  `copyForwards`-shift the payload tail on every commit so the varint
  length header could occupy fewer than its 10 reserved bytes. With
  five-deep OTLP nesting (ResourceSpans → ScopeSpans → Span →
  Event/Status/Link → KeyValue → AnyValue) every byte added at the
  inner level got shifted up the stack five times, giving O(N²) wall
  clock on body bytes. The encoder now records each commit and defers
  all length-header rewrites to a single linear compaction sweep
  inside `toOwnedSlice`. New `bench-micro` scenarios
  `micro_encode_spans_proto_{64,512,4096}` measure flat ~50 K spans/s
  throughput across the 64×–4096× batch range; the existing OTLP
  wire-parity tests pass byte-identical against the DevNW protobuf
  encoder. (PR-2, gitlab #36)

- **Bench baselines: PR-2 nested-encode captured.** Frozen
  `ReleaseFast` baseline for `micro_encode_spans_proto_{64,512,4096}`
  committed at `docs/performance/2026-04-27-pr-2-encoder/results/{baseline,latest}.json`
  with results.md (subject, build flags, capture date, source PR
  pointer, numbers table). Combined with the 2026-04-26 P0-1/P0-2/P0-4
  dirs, every micro-scenario in `benchmarks/micro/main.zig` now has a
  captured snapshot. **Partial close** of BENCH-BASELINES-MISSING — the
  remaining 18 perf gaps still need a bench probe authored before a
  baseline can be captured (plus 2 won't-do rows P1-4 / P1-12);
  reissued in `docs/PERF_GAP_ANALYSIS.md`
  §"Deferred bench probes". (BENCH-BASELINES-MISSING #166, partial)

### Changed

- **BREAKING:** `TracerProvider`'s `default_exporter` now wraps the
  supplied exporter in a `BatchSpanProcessor` (one async worker,
  5 s `schedule_delay_ms`) instead of a `SimpleSpanProcessor`.
  Aligns with every other OTel SDK; lifts blocking export off the
  producer thread. Migration: callers that need synchronous post-
  `end` visibility (most tests) should construct a
  `SimpleSpanProcessor` explicitly and pass it via the `processors`
  field, or call `tp.forceFlush(timeout_ms)` before reading the
  exporter. See `docs/adr/0003-default-bsp.md`. (P0-10)
- `BatchSpanProcessor` now honours `schedule_delay_ms` via a
  dedicated timer thread (gated on `-Dotel_use_devnw_pool=true`
  and `async_workers > 0`). Spans below `max_export_batch_size`
  no longer sit in the queue until the next forceFlush. (P0-9)
- `SpanState` is now reused via a mutex-guarded pool with arena
  retain-capacity semantics. Steady-state span recording is ~1.97×
  faster and uses 55% less allocator traffic. (P0-2)
- `AttributeSet.put` now uses an O(1) hash index. Per-span
  attribute ingestion at 120-attr prefill is **~11× faster**.
  (P0-1)
- `MeterProvider.pointFor` is now zero-alloc on the hit path via a
  fingerprint index. `Counter.add` / `Histogram.record` go from 3
  allocs/op to 0. (P0-4)

### Added

- **`OTEL_METRIC_EXPORT_INTERVAL` / `OTEL_METRIC_EXPORT_TIMEOUT`
  parsed onto `Config.metric_reader` (GAP-ENV-METRIC-INTERVAL,
  gitlab #35).** New `MetricReaderConfig` sub-struct on `Config`
  with `export_interval_ms` (spec default 60_000ms) and
  `export_timeout_ms` (spec default 30_000ms). `applyEnvFromMap`
  reads both vars and falls back to defaults on empty / non-numeric
  values. The `PeriodicExportingMetricReader` itself is tracked
  separately under #29 (Day-2); landing the env-var surface now means
  the reader can pick up operator-supplied values the moment it
  ships, with no further config plumbing required. Three
  `test/config.zig` cases pin defaults, parse, and invalid-fallback.
- **`OTEL_BSP_*` env-var family parsed onto `Config.bsp` and wired
  through to `BatchSpanProcessorOptions` (GAP-ENV-BSP, gitlab #33).**
  `applyEnvFromMap` now reads `OTEL_BSP_SCHEDULE_DELAY` (default
  5_000ms), `OTEL_BSP_EXPORT_TIMEOUT` (default 30_000ms),
  `OTEL_BSP_MAX_QUEUE_SIZE` (default 2048), and
  `OTEL_BSP_MAX_EXPORT_BATCH_SIZE` (default 512), populating the new
  `BatchSpanProcessorConfig` sub-struct on `Config`. Invalid values
  (empty, non-numeric, negative) fall back to spec defaults rather than
  failing config load. `TraceConfig.bsp_options` carries
  `BatchSpanProcessorOptions` through to `TracerProvider.init`, so the
  default-exporter path picks up the env-driven knobs at construction;
  the runtime BSP options struct gained the matching `export_timeout_ms`
  field. Four new `test/config.zig` cases pin defaults, parse,
  invalid-fallback, and the BSP options surface.
- **Service-level performance SLOs + runtime hard-criterion gate
  (PERF-SLO-DEFINE, gitlab #167).** New `docs/performance/SLO.md`
  (~290 lines) defines per-op latency and allocation ceilings
  anchored to the verified 2026-04-26 P0-1 / P0-4 baselines under
  `docs/performance/2026-04-26-p0-*/results/after.json`.
  `benchmarks/check_hard_criteria.zig` is extended with two new
  runtime rules: Rule 3 caps `micro_attr_put_update` p99 at 50 ns/op
  (1.6x headroom over the 31.92 ns/op floor); Rule 4 caps
  `micro_counter_add_4_attrs_hit` allocations at 0.005 allocs/op
  (3.3x headroom over the post-PR-1 / post-P0-4 0.0015 allocs/op
  floor). The checker accepts an optional `--micro <path>` JSON in
  addition to the pre-existing `--ref-a` / `--ref-b` comparison
  inputs; missing inputs skip cleanly so the step is safe to wire
  before every baseline is captured. New `make slo-check` target
  drives a fresh `bench-micro -Doptimize=ReleaseFast` + checker pass;
  `make ci` now includes `slo-check`. Verified against fresh
  ReleaseFast bench-micro output (28.24 ns/op p99 attr-update;
  0.0015 allocs/op counter-add hit) — both new rules PASS.
  Deferred drain-side / OTLP-encode SLO rows tracked under
  BENCH-BASELINES-MISSING (#166).
- **OTLP metric export path.** `OtlpHttpExporter.metricExporter()`
  posts `ExportMetricsServiceRequest` to `/v1/metrics`;
  `OtlpGrpcExporter.metricExporter()` routes through
  `MetricsService/Export`. The new
  `encodeMetricsProto` emits OTLP 1.10.0 wire shape for
  Sum (counter / up-down-counter), Gauge, and Histogram
  (with packed `bucket_counts` and `explicit_bounds`). The JSON
  variant routes through `../json` (DevNW `streamingEncoder`) when
  `-Dotel_use_devnw_json=true`. (GAP-OTLP-METRIC-EXPORT, gitlab #7)
- Runtime kill-switch on `Tracer`/`Meter`/`Logger` providers via
  `config.disabled` (mirrors the `OTEL_SDK_DISABLED` env var). (F-2)
- Real-loopback HTTP integration bench at level 6. (F-5)
- Per-call retry backoff sleep in OTLP/HTTP and OTLP/gRPC
  exporters; CPU no longer pegs on persistent failures. (P-N1, P-N2)
- Linux comptime guard around `LoopbackServer.wake()` raw syscalls
  for clean cross-OS bench compile errors. (Q35)

### Fixed

- **`Span.events` and `Span.links` now land on the OTLP wire
  (GAP-OTLP-WIRE-EVENTS-LINKS, gitlab #9).** Pre-fix the SDK tracked
  events on `Span.events` (`src/api/trace.zig:65-69`) and links on
  `Span.links` (`:60-63`), and the export contract carried them
  through to the encoder (`src/sdk/export.zig:37-38`), but the
  protobuf encoders dropped both on the floor — every `addEvent` /
  `recordException` and every `Link` recorded by an application
  disappeared on the wire. Collectors saw spans with no events and
  no links, even when applications had populated them. The in-repo
  encoder (`src/exporters/otlp_http/encode_proto.zig`) now emits
  `Span.events` at field 11 with `dropped_events_count` at field 12,
  and `Span.links` at field 13 with `dropped_links_count` at field 14,
  via new `writeEvent` / `writeLink` helpers. Sub-fields per
  `third_party/opentelemetry-proto-v1.10.0/opentelemetry/proto/trace/v1/trace.proto:222-239,252-291`
  — Event: time_unix_nano (1, fixed64), name (2, string), attributes
  (3, repeated KeyValue), dropped_attributes_count (4, uint32);
  Link: trace_id (1, bytes), span_id (2, bytes), trace_state
  (3, string), attributes (4, repeated KeyValue),
  dropped_attributes_count (5, uint32). The optional `Link.flags`
  (field 6, fixed32) is intentionally not emitted because the SDK's
  `Link` (`src/api/trace.zig:60-63`) does not track per-link trace
  flags. The DevNW encoder
  (`src/exporters/otlp_http/encode_proto_devnw.zig`) ships matching
  `ProtoMessages.Event` / `ProtoMessages.Link` descriptors plus the
  four new `Span` fields (events, dropped_events_count, links,
  dropped_links_count) interleaved between
  `dropped_attributes_count` and `status` so its reflective walk
  produces byte-identical output to the in-repo encoder. Empty
  events/links arrays emit zero bytes (proto3 default-omit), so
  spans without them stay byte-identical to the pre-fix wire shape.
  New regression tests in `test/otlp_span_events_links.zig`
  (7 tests: events at field 11 + names + times, event attributes
  nested at sub-field 3, links at field 13 with distinct trace/span
  ids, byte-identical no-events/no-links case, plus three DevNW
  parity assertions covering events-only / links-only / empty
  spans) FAIL on `main` pre-fix and PASS post-fix. The
  `test/otlp_wire_parity.zig` and `test/otlp_spans_multi_scope.zig`
  golden contracts continue to hold. (#9)
- **`Resource.schema_url` now lands on the OTLP wire
  (GAP-OTLP-WIRE-SCHEMA-URL, gitlab #26).** Pre-fix the SDK tracked
  the value on the `Resource` struct (`src/sdk/resource.zig:15`) but
  both encoder paths dropped it on the floor — collectors saw an
  unset `ResourceSpans.schema_url` and `ResourceMetrics.schema_url`
  even when applications populated it via a detector. The in-repo
  encoder (`src/exporters/otlp_http/encode_proto.zig`) now writes
  `ResourceSpans.schema_url` (proto field 3 — see
  `third_party/opentelemetry-proto-v1.10.0/opentelemetry/proto/trace/v1/trace.proto:64`)
  and `ResourceMetrics.schema_url` (field 3 — see
  `third_party/.../metrics/v1/metrics.proto:82`) once per batch at
  the parent message, after all `ScopeSpans` / `ScopeMetrics`
  sub-messages. The DevNW encoder
  (`src/exporters/otlp_http/encode_proto_devnw.zig`) declares the
  matching descriptor entry on `ProtoMessages.ResourceSpans` so its
  reflective walk produces byte-identical output. `Writer.writeString`
  short-circuits on empty input (proto3 default-omit), so the common
  case where no detector populated `schema_url` stays byte-identical
  to the pre-fix wire shape — the existing `test/otlp_wire_parity.zig`
  parity assertions continue to hold. Logs path is intentionally not
  wired here: there is no logs OTLP exporter yet (#8 Day-2); the
  future implementer should mirror this pattern and emit
  `ResourceLogs.schema_url` (field 3 — see
  `third_party/.../logs/v1/logs.proto:64`). New regression tests in
  `test/otlp_resource_schema_url.zig` (5 tests: span/metric set,
  span/metric empty-default-omit, DevNW byte parity) FAIL on `main`
  pre-fix and PASS post-fix. (#26)
- **Trace OTLP encoder now groups spans by `instrumentation_scope`.**
  `encodeSpansProto` (and the parallel `encodeSpansProtoDevnw` path)
  in `src/exporters/otlp_http.zig` previously took
  `items[0].instrumentation_scope` for the entire batch and emitted
  one `ScopeSpans` block. When a batch contained spans from multiple
  tracers (different `(name, version, schema_url)`) every span past
  index 0 was mislabelled as belonging to the first tracer's scope —
  a wire-correctness defect that downstream OTLP backends could not
  recover from. The encoder now passes the batch through a new
  `groupSpansByScope` helper (mirroring the metrics-side
  `groupByScope` pattern but keyed on the full
  `(name, version, schema_url)` tuple) and emits one `ScopeSpans`
  per distinct scope. `ScopeSpans.schema_url` (proto field 3) is
  wired through both encoder paths. Single-scope batches stay
  byte-identical to the pre-fix wire shape (proto3 default-omit
  on the empty `schema_url`), so the common case takes no perf
  hit. New regression tests in `test/otlp_spans_multi_scope.zig`
  (5 tests: multi-scope by name/version/schema_url, single-scope
  byte-parity fast path, DevNW↔in-repo wire parity) FAIL on `main`
  pre-fix and PASS post-fix. PR-5 (#138) replaces the linear scan
  inside `groupSpansByScope` with a hash-keyed bucket table next.
  (PR-3, #136)
- **`MeterProvider.pointFor` race fix.** Concurrent
  `Counter.add` / `Histogram.record` / `Gauge.set` calls — and a
  concurrent `collect()` — now run under a per-instrument
  `InstrumentMutex`. The old code mutated `inst.points`
  (ArrayList grow) and `inst.points_index` (HashMap put) without
  synchronisation, so two threads racing on a fingerprint miss
  would tear the slice header, dangle a `&items[idx]` pointer
  across a re-grow, or trip a HashMap pointer-stability assert.
  `pointIndexFor` now returns indices instead of pointers and the
  record-paths hold the lock from index resolution through the
  value mutation; `collect()` deep-copies attribute sets and
  histogram buffers under the lock so the snapshot fully detaches
  from `inst.points`. New helper `freeSnapshot(allocator, snap)`
  tears down the cloned storage. Coverage in
  `test/metrics_concurrency.zig` (single-threaded shape stability,
  2-thread record stress, writer-vs-collector stress); the
  pre-fix run reliably crashes with `panic: reached unreachable
  code` inside `std.HashMap.getOrPutContextAdapted` when the two
  writers hit the same fingerprint window. Hot-path perf within
  ±5% of pre-fix (`micro_counter_add_4_attrs_hit` -2.6%,
  `micro_histogram_record_4_attrs_hit` -0.4%). (PR-1, #135)
- `InstrumentationScope` now propagates from the `Tracer` value to
  the recorded `SpanState` instead of being clobbered with an empty
  scope. OTLP wire output groups spans correctly under their
  originating `ScopeSpans`. (GAP #1, #3)

## [0.1.31] - 2026-12-14

### Changed

- Update TLS to v0.1.29 and grpc-zig to v0.1.17 with verified package hashes for SONNY-6477 dependency convergence.

## [0.1.30] - 2026-11-17

### Changed

- grpc-zig v0.1.15 -> v0.1.16, the version geode pins: its std_shim takes
  entropy from std.Io randomSecure (portable; an entropy failure is an
  error) instead of looping on the raw Linux getrandom syscall, which spun
  forever on a permanent error and trapped on macOS. otel's consumers then
  resolve a single grpc-zig (SONNY-6630).

## [0.1.29] - 2026-11-16

### Changed

- slog v0.1.16, json v0.1.21, yaml v0.1.11, config v0.1.19, metrics v0.1.10,
  tls v0.1.28 and thread-pool v0.2.11, so otel and its consumers resolve a
  single thread-pool instead of v0.2.9, v0.2.10 and v0.2.11 side by side
  (SONNY-6630).

## [0.1.25] - 2026-10-11

### Changed

- Dependencies converge on one version per package: fips v0.1.3 (through
  tls v0.1.22 and grpc-zig v0.1.14), thread-pool v0.2.8, slog v0.1.14,
  json v0.1.19, yaml v0.1.9, config v0.1.17 and metrics v0.1.8.
- CI: create GitLab Releases with the job token.

## [0.1.19] - 2026-09-12

### Changed

- Converge thread_pool v0.2.7, fips v0.1.1, protobuf v0.1.5, config v0.1.13 (GAP-0838 diamond sync).

## [0.1.18] - 2026-09-12

### Changed

- Converge thread_pool v0.2.7, fips v0.1.1, protobuf v0.1.5 (GAP-0838 diamond sync).

## [0.1.0] - YYYY-MM-DD

### Added

- Initial release
- Basic functionality
- Documentation and examples

[Unreleased]: https://gitlab.com/devnw/zig/otel/-/compare/v0.1.0...HEAD
[0.1.0]: https://gitlab.com/devnw/zig/otel/-/releases/v0.1.0
