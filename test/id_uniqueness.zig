// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// ENG-8165: a generator shared by threads, or copied by `fork`, must not
// repeat IDs. Run this file with the thread sanitizer as well when changing
// `src/internal/id.zig`: `zig build test -Dtsan=true`.

const std = @import("std");
const builtin = @import("builtin");
const otel = @import("otel");

const id = otel.internal.id;
const allocator = std.testing.allocator;
const posix = std.posix;

const thread_count = 8;

/// Runs `drawFn` in all threads at once, each on its own part of `ids`.
fn drawInThreads(ids: []u64, context: anytype, comptime drawFn: fn (@TypeOf(context), []u64) void) !void {
    const Worker = struct {
        fn run(ctx: @TypeOf(context), part: []u64, waiting: *std.atomic.Value(u32)) void {
            _ = waiting.fetchSub(1, .acq_rel);
            while (waiting.load(.acquire) != 0) std.Thread.yield() catch {};
            drawFn(ctx, part);
        }
    };
    var waiting: std.atomic.Value(u32) = .init(thread_count);
    var threads: [thread_count]std.Thread = undefined;
    const part_len = ids.len / thread_count;
    for (&threads, 0..) |*thread, i| {
        thread.* = try std.Thread.spawn(.{}, Worker.run, .{ context, ids[i * part_len ..][0..part_len], &waiting });
    }
    for (threads) |thread| thread.join();
}

fn expectDistinct(ids: []u64) !void {
    std.mem.sortUnstable(u64, ids, {}, std.sort.asc(u64));
    var repeated: usize = 0;
    for (ids[1..], ids[0 .. ids.len - 1]) |a, b| repeated += @intFromBool(a == b);
    try std.testing.expectEqual(@as(usize, 0), repeated);
}

fn drawSpanIds(random: *id.Random, ids: []u64) void {
    for (ids) |*out| out.* = @bitCast(random.generator().nextSpanId().bytes);
}

/// The first half of each trace ID, which is distinct on its own.
fn drawTraceIds(random: *id.Random, ids: []u64) void {
    for (ids) |*out| out.* = @bitCast(random.generator().nextTraceId().bytes[0..8].*);
}

test "threads that share a generator get distinct IDs" {
    const ids = try allocator.alloc(u64, thread_count * 50_000);
    defer allocator.free(ids);
    var random = id.Random.initFromCsprng();

    try drawInThreads(ids, &random, drawSpanIds);
    try expectDistinct(ids);
    try drawInThreads(ids, &random, drawTraceIds);
    try expectDistinct(ids);
}

test "threads that share a provider get distinct span IDs" {
    const ids = try allocator.alloc(u64, thread_count * 20_000);
    defer allocator.free(ids);
    var provider = try otel.sdk.trace.TracerProvider.init(allocator, .{ .sampler = otel.sdk.trace.alwaysOff() });
    defer provider.deinit();

    try drawInThreads(ids, &provider, struct {
        fn draw(shared: *otel.sdk.trace.TracerProvider, out: []u64) void {
            const tracer = shared.tracer(.{ .name = "eng-8165" });
            for (out) |*slot| {
                const span = tracer.startSpan(.empty(), "work", .{}) catch @panic("startSpan failed");
                slot.* = @bitCast(span.sc.span_id.bytes);
            }
        }
    }.draw);
    try expectDistinct(ids);
}

test "threads that share an exporter get distinct backoff samples" {
    const samples = try allocator.alloc(u64, thread_count * 20_000);
    defer allocator.free(samples);
    var exporter = try otel.exporters.otlp_http.OtlpHttpExporter.init(allocator, .{
        .endpoint = "http://collector.example.com:4318",
    });
    defer exporter.deinit();

    try drawInThreads(samples, &exporter, struct {
        fn draw(shared: *otel.exporters.otlp_http.OtlpHttpExporter, out: []u64) void {
            for (out) |*slot| slot.* = shared.prng.random().int(u64);
        }
    }.draw);
    try expectDistinct(samples);
}

test "init with a seed is reproducible and depends on the seed" {
    var a = id.Random.init(42);
    var b = id.Random.init(42);
    var c = id.Random.init(43);
    for (0..100) |_| {
        const trace = a.generator().nextTraceId();
        const span = a.generator().nextSpanId();
        try std.testing.expectEqual(trace, b.generator().nextTraceId());
        try std.testing.expectEqual(span, b.generator().nextSpanId());
        try std.testing.expect(!std.meta.eql(trace, c.generator().nextTraceId()));
        try std.testing.expect(!std.meta.eql(span, c.generator().nextSpanId()));
    }
}

const ids_per_process = 64;
const ProcessIds = [ids_per_process]u64;

const ForkError = error{ SystemCallFailed, ChildFailed };

fn check(rc: anytype) ForkError!@TypeOf(rc) {
    return if (posix.errno(rc) == .SUCCESS) rc else error.SystemCallFailed;
}

fn exitProcess(code: u8) noreturn {
    if (builtin.link_libc) std.c._exit(code);
    std.os.linux.exit_group(code);
}

/// Forks `generations` deep and returns the IDs the youngest process draws
/// from its copy of `random`.
fn drawAfterFork(random: *id.Random, generations: u32) ForkError!ProcessIds {
    var pipe: [2]posix.fd_t = undefined;
    _ = try check(posix.system.pipe(&pipe));
    const pid = try check(posix.system.fork());
    if (pid == 0) {
        const ids = childIds(random, generations) catch exitProcess(1);
        const written = posix.system.write(pipe[1], @ptrCast(&ids), @sizeOf(ProcessIds));
        exitProcess(@intFromBool(written != @sizeOf(ProcessIds)));
    }
    defer _ = posix.system.close(pipe[0]);
    _ = posix.system.close(pipe[1]);

    var ids: ProcessIds = undefined;
    const received = try check(posix.system.read(pipe[0], @ptrCast(&ids), @sizeOf(ProcessIds)));
    if (builtin.link_libc) {
        _ = try check(std.c.waitpid(pid, null, 0));
    } else {
        var status: u32 = undefined;
        _ = try check(std.os.linux.waitpid(@intCast(pid), &status, 0));
    }
    if (received != @sizeOf(ProcessIds)) return error.ChildFailed;
    return ids;
}

fn childIds(random: *id.Random, generations: u32) ForkError!ProcessIds {
    if (generations > 1) return drawAfterFork(random, generations - 1);
    var ids: ProcessIds = undefined;
    drawSpanIds(random, ids[0 .. ids_per_process / 2]);
    drawTraceIds(random, ids[ids_per_process / 2 ..]);
    return ids;
}

const can_fork = switch (builtin.os.tag) {
    .linux => true,
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => builtin.link_libc,
    else => false,
};

test "parent, children and grandchild get distinct IDs after fork" {
    if (!can_fork) return error.SkipZigTest;
    var random = id.Random.initFromCsprng();
    _ = random.generator().nextSpanId();

    // The parent draws last, so that all start from the same state.
    var ids: [4]ProcessIds = undefined;
    ids[0] = try drawAfterFork(&random, 1);
    ids[1] = try drawAfterFork(&random, 1);
    ids[2] = try drawAfterFork(&random, 2);
    drawSpanIds(&random, ids[3][0 .. ids_per_process / 2]);
    drawTraceIds(&random, ids[3][ids_per_process / 2 ..]);
    try expectDistinct(@as(*[4 * ids_per_process]u64, @ptrCast(&ids)));
}
