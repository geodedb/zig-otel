// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// ENG-8142: the wall clock, sleeping and ID seeding use the real system
// facilities on every supported platform. `build.zig` runs this file with and
// without libc. Run it for Windows as well (Wine is enough) when changing
// `src/internal/clock.zig` or `src/internal/id.zig`.

const std = @import("std");
const otel = @import("otel");

const clock = otel.internal.clock;
const id = otel.internal.id;
const Clock = std.Io.Clock;

const io = std.testing.io;
const max_clock_skew_ns: i96 = 5 * std.time.ns_per_s;

test "wall clock agrees with the system clock" {
    const expected = Clock.Timestamp.now(io, .real).raw.nanoseconds;
    const actual: i96 = clock.unixNanoNow();
    try std.testing.expect(@abs(actual - expected) < max_clock_skew_ns);
    try std.testing.expect(clock.default.now() != 0);
}

test "wall clock advances in steps finer than the system tick" {
    // GetSystemTimeAsFileTime would advance by whole ticks (up to 15.6 ms).
    const start = clock.unixNanoNow();
    var smallest_step: u64 = std.math.maxInt(u64);
    var previous = start;
    var samples: usize = 0;
    while (samples < 1_000_000) : (samples += 1) {
        const now = clock.unixNanoNow();
        if (now > previous) smallest_step = @min(smallest_step, now - previous);
        previous = now;
    }
    try std.testing.expect(smallest_step < std.time.ns_per_ms / 2);
}

test "sleepNs blocks for about the requested time" {
    const requested: i96 = 200 * std.time.ns_per_ms;
    // Windows may wake a sleeper up to one timer tick early.
    const tolerance: i96 = 20 * std.time.ns_per_ms;
    const start = Clock.Timestamp.now(io, .awake).raw.nanoseconds;
    const wall_start = clock.unixNanoNow();
    clock.sleepNs(@intCast(requested));
    const wall_elapsed = @as(i96, clock.unixNanoNow()) - wall_start;
    const elapsed = Clock.Timestamp.now(io, .awake).raw.nanoseconds - start;
    try std.testing.expect(elapsed >= requested - tolerance);
    try std.testing.expect(wall_elapsed >= requested - tolerance);
    // Generous, because test machines may be heavily loaded.
    try std.testing.expect(elapsed < 30 * std.time.ns_per_s);
}

test "sleepNs accepts zero and sub-tick durations" {
    clock.sleepNs(0);
    clock.sleepNs(1);
    clock.sleepNs(150);
}

test "seeds and generated IDs differ within a process" {
    try std.testing.expect(id.csprngU64() != id.csprngU64());

    var first = id.Random.initFromCsprng();
    var second = id.Random.initFromCsprng();
    const a = first.generator().nextTraceId();
    const b = second.generator().nextTraceId();
    try std.testing.expect(a.isValid() and b.isValid());
    try std.testing.expect(!std.mem.eql(u8, &a.bytes, &b.bytes));
}

test "seeds come from the system random source, not the fallback" {
    // Only this check notices a source that always fails: the fallback also
    // gives distinct IDs.
    const before = id.seedReads();
    _ = id.csprngU64();
    const after = id.seedReads();
    try std.testing.expectEqual(before.system + 1, after.system);
    try std.testing.expectEqual(before.fallback, after.fallback);

    _ = id.Random.initFromCsprng();
    // One read per 64 bits of state: fewer would make IDs collide more often.
    try std.testing.expectEqual(after.system + 3, id.seedReads().system);
    try std.testing.expectEqual(before.fallback, id.seedReads().fallback);
}

test "random bytes fill buffers of any length" {
    id.fillCsprngBytesPub(&.{});
    var large: [1031]u8 = @splat(0);
    id.fillCsprngBytesPub(&large);
    // 16 zero bytes in a row in random data: probability about 2^-118.
    var run: usize = 0;
    for (large) |byte| {
        run = if (byte == 0) run + 1 else 0;
        try std.testing.expect(run < 16);
    }
}
