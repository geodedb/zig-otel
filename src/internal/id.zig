// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// W3C-compatible TraceId (16 bytes) and SpanId (8 bytes), plus a pluggable
// IdGenerator with deterministic and random implementations. The SDK never
// pulls randomness directly so tests get reproducible IDs.

const std = @import("std");
const builtin = @import("builtin");
const fork_token = @import("fork_token.zig");

pub const trace_id_bytes: usize = 16;
pub const span_id_bytes: usize = 8;

pub const TraceId = struct {
    bytes: [trace_id_bytes]u8,

    pub const invalid: TraceId = .{ .bytes = .{0} ** trace_id_bytes };

    pub fn isValid(self: TraceId) bool {
        for (self.bytes) |b| if (b != 0) return true;
        return false;
    }

    /// 32-char lowercase hex.
    pub fn writeHex(self: TraceId, out: *[32]u8) void {
        bytesToHex(self.bytes[0..], out);
    }

    pub fn toHex(self: TraceId) [32]u8 {
        var out: [32]u8 = undefined;
        self.writeHex(&out);
        return out;
    }

    pub fn parseHex(text: []const u8) !TraceId {
        if (text.len != 32) return error.InvalidTraceIdLength;
        var t: TraceId = .invalid;
        try hexToBytes(text, t.bytes[0..]);
        return t;
    }
};

pub const SpanId = struct {
    bytes: [span_id_bytes]u8,

    pub const invalid: SpanId = .{ .bytes = .{0} ** span_id_bytes };

    pub fn isValid(self: SpanId) bool {
        for (self.bytes) |b| if (b != 0) return true;
        return false;
    }

    pub fn writeHex(self: SpanId, out: *[16]u8) void {
        bytesToHex(self.bytes[0..], out);
    }

    pub fn toHex(self: SpanId) [16]u8 {
        var out: [16]u8 = undefined;
        self.writeHex(&out);
        return out;
    }

    pub fn parseHex(text: []const u8) !SpanId {
        if (text.len != 16) return error.InvalidSpanIdLength;
        var s: SpanId = .invalid;
        try hexToBytes(text, s.bytes[0..]);
        return s;
    }
};

pub const TraceFlags = packed struct(u8) {
    sampled: bool = false,
    _reserved: u7 = 0,

    pub fn toByte(self: TraceFlags) u8 {
        return @bitCast(self);
    }

    pub fn fromByte(b: u8) TraceFlags {
        return @bitCast(b);
    }
};

const hex_alphabet = "0123456789abcdef";

fn bytesToHex(in: []const u8, out: []u8) void {
    std.debug.assert(out.len >= in.len * 2);
    for (in, 0..) |b, i| {
        out[i * 2] = hex_alphabet[(b >> 4) & 0x0f];
        out[i * 2 + 1] = hex_alphabet[b & 0x0f];
    }
}

fn hexNibble(c: u8) !u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => error.InvalidHex,
    };
}

fn hexToBytes(text: []const u8, out: []u8) !void {
    if (text.len != out.len * 2) return error.InvalidHex;
    var i: usize = 0;
    while (i < out.len) : (i += 1) {
        const hi = try hexNibble(text[i * 2]);
        const lo = try hexNibble(text[i * 2 + 1]);
        out[i] = (hi << 4) | lo;
    }
}

/// Pluggable ID generator. The SDK passes one to TracerProvider.init.
pub const IdGenerator = struct {
    ctx: ?*anyopaque,
    nextTraceIdFn: *const fn (?*anyopaque) TraceId,
    nextSpanIdFn: *const fn (?*anyopaque) SpanId,

    pub fn nextTraceId(self: IdGenerator) TraceId {
        return self.nextTraceIdFn(self.ctx);
    }

    pub fn nextSpanId(self: IdGenerator) SpanId {
        return self.nextSpanIdFn(self.ctx);
    }
};

/// Cheap IDs that are random enough to be unique, but neither secret nor
/// cryptographic: whoever sees a few of them may be able to compute the
/// others. Callers who need more should plug in their own generator.
///
/// Any number of threads may share one generator, and after `fork` parent and
/// child continue with different IDs. For how likely an ID repeats, see
/// `words`.
pub const Random = struct {
    // fips-exempt: non-security — trace/span ID generation; W3C correlation IDs,
    // not secrets or keys (see doc-comment above).
    start: u64,
    /// One per half of a trace ID, each combined with its half of the
    /// `fork_token` of the process that created the generator.
    keys: [2]u64,
    counter: Counter = .{},

    /// Deterministic: within one thread, the same seed gives the same IDs.
    /// All three words of the state are derived from `seed`, so generators
    /// with random seeds repeat each other's IDs with the probability that
    /// 64-bit seeds are equal, not that of 128-bit IDs.
    pub fn init(seed: u64) Random {
        const start = mix64(seed);
        // Not `mix64(start)`: that is the first position in `words`, and the
        // two would cancel out.
        const first = mix64(~start);
        return initFromWords(start, .{ first, mix64(~first) });
    }

    /// GAP-SEC-H-5: all three words of the state come from the OS CSPRNG, so
    /// that generators, in one process or in several, repeat each other's
    /// IDs only by chance. That makes the IDs unique, not secret. Use this in
    /// production.
    ///
    /// Not covered: a weaker seed when the OS source fails (see
    /// `csprngU64`), copies of this struct, and copies of a whole process
    /// other than by `fork` on Linux, macOS and the BSDs, such as restored
    /// snapshots of virtual machines or Cygwin's `fork` on Windows. Those
    /// continue with the same IDs.
    pub fn initFromCsprng() Random {
        return initFromWords(csprngU64(), .{ csprngU64(), csprngU64() });
    }

    fn initFromWords(start: u64, keys: [2]u64) Random {
        const process = fork_token.current();
        return .{ .start = start, .keys = .{ keys[0] ^ process[0], keys[1] ^ process[1] } };
    }

    pub fn generator(self: *Random) IdGenerator {
        return .{ .ctx = self, .nextTraceIdFn = randomTraceId, .nextSpanIdFn = randomSpanId };
    }

    /// The same values as a `std.Random`, also safe to share.
    pub fn random(self: *Random) std.Random {
        return .init(self, fill);
    }

    fn fill(self: *Random, buf: []u8) void {
        var rest = buf;
        while (rest.len > 0) {
            const bytes: [8]u8 = @bitCast(std.mem.nativeToLittle(u64, self.next()[0]));
            const len = @min(rest.len, bytes.len);
            @memcpy(rest[0..len], bytes[0..len]);
            rest = rest[len..];
        }
    }

    fn next(self: *Random) [2]u64 {
        const process = fork_token.current();
        return self.words(self.counter.next(@truncate(process[0])), process);
    }

    /// The two halves of a trace ID; a span ID is the first. `process` is the
    /// token of the calling process, which cancels out in the one that
    /// created the generator.
    ///
    /// `mix64` is a bijection, and so is adding or xoring a constant. Hence:
    /// - In one process the first half never repeats, whichever threads draw,
    ///   because no two get the same `count`.
    /// - For any `count` and `keys[0]`, `start` and `keys[1]` map one to one
    ///   to the pair. With a random seed each trace ID is therefore uniform
    ///   over 128 bits, and two IDs of independent generators are equal with
    ///   probability 2^-128. For span IDs it is 2^-64.
    /// - After `fork` each half depends on its own random half of the new
    ///   token, so the same holds between the processes, up to the bits that
    ///   the token lacks (see `fork_token`).
    fn words(self: *const Random, count: u64, process: [2]u64) [2]u64 {
        const position = mix64(self.start +% count);
        return .{
            mix64(position ^ self.keys[0] ^ process[0]),
            mix64(position +% (self.keys[1] ^ process[1])),
        };
    }
};

const Counter = if (@bitSizeOf(usize) >= 64) AtomicCounter else LockedCounter;

const AtomicCounter = struct {
    value: std.atomic.Value(u64) = .init(0),

    fn next(self: *AtomicCounter, _: u32) u64 {
        return self.value.fetchAdd(1, .monotonic);
    }
};

/// For systems that have only 32-bit atomics. Two atomic halves cannot
/// replace the lock: a thread that sleeps between them while others draw 2^31
/// values combines halves that do not belong together.
///
/// The lock names the process of its holder. `fork` copies it, but not the
/// thread that would release it, so a child takes over a lock of another
/// process. It may find `value` half written, which does no harm: its IDs
/// differ from those of its parent for any count.
///
/// A signal handler that draws an ID while its own thread does waits forever.
const LockedCounter = struct {
    value: u64 = 0,
    holder: std.atomic.Value(u32) = .init(unlocked),

    /// No half of a `fork_token` ends in 32 zero bits on 32-bit systems.
    const unlocked = 0;

    fn next(self: *LockedCounter, process: u32) u64 {
        self.lock(process);
        defer self.holder.store(unlocked, .release);
        const value = self.value;
        self.value = value +% 1;
        return value;
    }

    fn lock(self: *LockedCounter, process: u32) void {
        while (true) {
            const seen = self.holder.load(.monotonic);
            if (seen != process and self.holder.cmpxchgWeak(seen, process, .acquire, .monotonic) == null) return;
            // The holder may wait for this processor.
            if (can_yield) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
    }

    const can_yield = switch (builtin.os.tag) {
        .linux, .windows => true,
        else => false,
    };
};

/// Seed for trace IDs (GAP-SEC-H-5) and exporter backoff jitter
/// (GAP-SEC-L-5), read from the OS CSPRNG. Zig 0.16 offers randomness only
/// through `Io`, which is not available where these are constructed, so this
/// asks the OS directly.
///
/// Telemetry must not stop the program, so when the OS source fails this logs
/// a warning once and returns `fallbackSeed`, which differs between processes
/// and calls but can be guessed. That is acceptable for correlation IDs and
/// jitter, not for secrets.
///
/// Systems without a source in `fillFromSystem` (such as freestanding and UEFI)
/// always use the fallback, without a warning. Where they also lack a clock
/// and process IDs, the seed can repeat between runs: programs for them must
/// pass their own `IdGenerator`.
pub fn csprngU64() u64 {
    return seedFrom(fillRandom);
}

fn seedFrom(comptime source: fn ([]u8) EntropyError!void) u64 {
    var buf: [8]u8 = undefined;
    source(&buf) catch |err| {
        if (has_random_source) warnFallbackOnce(err);
        return fallbackSeed();
    };
    return std.mem.readInt(u64, &buf, .little);
}

/// Fills `buf` from the OS CSPRNG. Callers use the bytes as a secret (the
/// gRPC loopback test server's session token, GAP-SEC-M-1), so this panics
/// rather than return guessable bytes when the OS source fails.
pub fn fillCsprngBytesPub(buf: []u8) void {
    fillRandom(buf) catch @panic("otel: the system random source is unavailable");
}

const EntropyError = error{EntropyUnavailable};

var system_reads: std.atomic.Value(usize) = .init(0);

/// How often this process read the system random source and how often it had
/// to use the fallback. For tests and diagnosis.
pub fn seedReads() struct { system: usize, fallback: usize } {
    return .{ .system = system_reads.load(.monotonic), .fallback = fallback_calls.load(.monotonic) };
}

const has_random_source = switch (builtin.os.tag) {
    .linux, .windows, .wasi => true,
    else => has_arc4random,
};

const has_arc4random = switch (builtin.os.tag) {
    .driverkit,
    .ios,
    .maccatalyst,
    .macos,
    .tvos,
    .visionos,
    .watchos,
    .freebsd,
    .netbsd,
    .openbsd,
    .dragonfly,
    => true,
    else => false,
};

fn fillRandom(buf: []u8) EntropyError!void {
    if (buf.len == 0) return;
    try fillFromSystem(buf);
    _ = system_reads.fetchAdd(1, .monotonic);
}

fn fillFromSystem(buf: []u8) EntropyError!void {
    if (has_arc4random) return std.c.arc4random_buf(buf.ptr, buf.len);
    switch (builtin.os.tag) {
        .linux => return fillRandomLinux(buf),
        .windows => return fillRandomWindows(buf),
        .wasi => if (std.os.wasi.random_get(buf.ptr, buf.len) != .SUCCESS) return error.EntropyUnavailable,
        // Without a clock here either, the seed would be the same in every process.
        .emscripten, .haiku, .illumos, .serenity => @compileError("otel has no random source for " ++ @tagName(builtin.os.tag)),
        else => return error.EntropyUnavailable,
    }
}

fn fillRandomLinux(buf: []u8) EntropyError!void {
    const linux = std.os.linux;
    var filled: usize = 0;
    while (filled < buf.len) {
        const rc = linux.getrandom(buf[filled..].ptr, buf.len - filled, 0);
        // Not `std.posix.errno`: with libc that expects libc's return values
        // and takes a failed raw system call for success.
        switch (linux.errno(rc)) {
            .SUCCESS => filled += rc,
            .INTR => {},
            else => return error.EntropyUnavailable,
        }
    }
}

const bcrypt = struct {
    const use_system_preferred_rng: std.os.windows.ULONG = 0x00000002;

    extern "bcrypt" fn BCryptGenRandom(
        algorithm: ?*anyopaque,
        buffer: [*]u8,
        buffer_len: std.os.windows.ULONG,
        flags: std.os.windows.ULONG,
    ) callconv(.winapi) std.os.windows.NTSTATUS;
};

// `std.Io.Threaded` opens the CNG device instead, which some Wine versions lack.
fn fillRandomWindows(buf: []u8) EntropyError!void {
    var rest = buf;
    while (rest.len > 0) {
        const len = std.math.lossyCast(std.os.windows.ULONG, rest.len);
        const status = bcrypt.BCryptGenRandom(null, rest.ptr, len, bcrypt.use_system_preferred_rng);
        if (status != .SUCCESS) return error.EntropyUnavailable;
        rest = rest[len..];
    }
}

var fallback_warned: std.atomic.Value(bool) = .init(false);
var fallback_calls: std.atomic.Value(usize) = .init(0);

fn warnFallbackOnce(err: EntropyError) void {
    if (fallback_warned.swap(true, .monotonic)) return;
    std.log.scoped(.otel).warn("no system randomness ({t}); trace and span IDs are guessable", .{err});
}

/// Mixes what tells processes and calls apart: the time, the process ID, a
/// stack address (random under ASLR) and a call counter.
fn fallbackSeed() u64 {
    const call = fallback_calls.fetchAdd(1, .monotonic);
    const inputs = [_]u64{
        @import("clock.zig").unixNanoNow(),
        fork_token.processId(),
        @intFromPtr(&call),
        call,
    };
    var seed: u64 = 0;
    for (inputs) |input| seed = mix64(seed ^ input);
    return seed;
}

/// The SplitMix64 step: a bijection, so different inputs stay different.
fn mix64(value: u64) u64 {
    var z = value +% 0x9E3779B97F4A7C15;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}

fn randomTraceId(ctx: ?*anyopaque) TraceId {
    const self: *Random = @ptrCast(@alignCast(ctx.?));
    var t: TraceId = undefined;
    while (true) {
        const words = self.next();
        std.mem.writeInt(u64, t.bytes[0..8], words[0], .little);
        std.mem.writeInt(u64, t.bytes[8..16], words[1], .little);
        if (t.isValid()) return t;
    }
}

fn randomSpanId(ctx: ?*anyopaque) SpanId {
    const self: *Random = @ptrCast(@alignCast(ctx.?));
    var s: SpanId = undefined;
    while (true) {
        std.mem.writeInt(u64, &s.bytes, self.next()[0], .little);
        if (s.isValid()) return s;
    }
}

/// Returns a fixed sequence of pre-canned IDs. Useful for golden tests.
/// Threads may share it; which of them gets which ID is then undefined.
pub const Sequence = struct {
    trace_ids: []const TraceId,
    span_ids: []const SpanId,
    trace_idx: usize = 0,
    span_idx: usize = 0,

    pub fn init(trace_ids: []const TraceId, span_ids: []const SpanId) Sequence {
        return .{ .trace_ids = trace_ids, .span_ids = span_ids };
    }

    pub fn generator(self: *Sequence) IdGenerator {
        return .{ .ctx = self, .nextTraceIdFn = sequenceTrace, .nextSpanIdFn = sequenceSpan };
    }
};

fn sequenceTrace(ctx: ?*anyopaque) TraceId {
    const self: *Sequence = @ptrCast(@alignCast(ctx.?));
    if (self.trace_ids.len == 0) return .invalid;
    return self.trace_ids[@atomicRmw(usize, &self.trace_idx, .Add, 1, .monotonic) % self.trace_ids.len];
}

fn sequenceSpan(ctx: ?*anyopaque) SpanId {
    const self: *Sequence = @ptrCast(@alignCast(ctx.?));
    if (self.span_ids.len == 0) return .invalid;
    return self.span_ids[@atomicRmw(usize, &self.span_idx, .Add, 1, .monotonic) % self.span_ids.len];
}

test "trace id hex roundtrip" {
    const t: TraceId = .{ .bytes = .{ 0x4b, 0xf9, 0x2f, 0x35, 0x77, 0xb3, 0x4d, 0xa6, 0xa3, 0xce, 0x92, 0x9d, 0x0e, 0x0e, 0x47, 0x36 } };
    try std.testing.expect(t.isValid());
    const hex = t.toHex();
    try std.testing.expectEqualStrings("4bf92f3577b34da6a3ce929d0e0e4736", hex[0..]);
    const round = try TraceId.parseHex(hex[0..]);
    try std.testing.expectEqualSlices(u8, t.bytes[0..], round.bytes[0..]);
}

test "span id hex roundtrip" {
    const s: SpanId = .{ .bytes = .{ 0x00, 0xf0, 0x67, 0xaa, 0x0b, 0xa9, 0x02, 0xb7 } };
    const hex = s.toHex();
    try std.testing.expectEqualStrings("00f067aa0ba902b7", hex[0..]);
    const round = try SpanId.parseHex(hex[0..]);
    try std.testing.expectEqualSlices(u8, s.bytes[0..], round.bytes[0..]);
}

test "invalid IDs are detected" {
    try std.testing.expect(!TraceId.invalid.isValid());
    try std.testing.expect(!SpanId.invalid.isValid());
}

test "trace flags pack to byte" {
    const sampled: TraceFlags = .{ .sampled = true };
    try std.testing.expectEqual(@as(u8, 0x01), sampled.toByte());
    try std.testing.expectEqual(@as(u8, 0x00), TraceFlags.fromByte(0x00).toByte());
}

test "sequence generator yields preset IDs" {
    var seq = Sequence.init(
        &.{TraceId{ .bytes = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 } }},
        &.{SpanId{ .bytes = .{ 16, 17, 18, 19, 20, 21, 22, 23 } }},
    );
    const g = seq.generator();
    const t = g.nextTraceId();
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 }, t.bytes[0..]);
    const s = g.nextSpanId();
    try std.testing.expectEqualSlices(u8, &.{ 16, 17, 18, 19, 20, 21, 22, 23 }, s.bytes[0..]);
}

test "the 32-bit counter counts right when threads carry into its high word" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const thread_count = 8;
    const draws = 1000;
    const Worker = struct {
        fn run(counter: *LockedCounter, waiting: *std.atomic.Value(u32), out: *[draws]u64) void {
            _ = waiting.fetchSub(1, .acq_rel);
            while (waiting.load(.acquire) != 0) std.Thread.yield() catch {};
            for (out) |*value| value.* = counter.next(1);
        }
    };
    for (0..200) |_| {
        const start = std.math.maxInt(u32) - thread_count * draws / 2;
        var counter: LockedCounter = .{ .value = start };
        var waiting: std.atomic.Value(u32) = .init(thread_count);
        var values: [thread_count][draws]u64 = undefined;
        var threads: [thread_count]std.Thread = undefined;
        for (&threads, &values) |*thread, *out| thread.* = try std.Thread.spawn(.{}, Worker.run, .{ &counter, &waiting, out });
        for (threads) |thread| thread.join();

        const all: *[thread_count * draws]u64 = @ptrCast(&values);
        std.mem.sortUnstable(u64, all, {}, std.sort.asc(u64));
        for (all, 0..) |value, i| try std.testing.expectEqual(@as(u64, start) + i, value);
    }
}

test "the 32-bit counter takes over the lock of another process" {
    var counter: LockedCounter = .{ .value = 7, .holder = .init(1) };
    try std.testing.expectEqual(@as(u64, 7), counter.next(2));
    try std.testing.expectEqual(@as(u64, 8), counter.next(2));
}

test "each half of a trace ID has its own seed word and half of the fork token" {
    const random = Random.initFromWords(1, .{ 2, 3 });
    const process = fork_token.current();
    const ids = random.words(0, process);

    const other_seeds = [2]Random{ .initFromWords(1, .{ 4, 3 }), .initFromWords(1, .{ 2, 4 }) };
    const other_tokens = [2][2]u64{ .{ ~process[0], process[1] }, .{ process[0], ~process[1] } };
    for (other_seeds, other_tokens, 0..) |other, token, half| {
        for ([_][2]u64{ other.words(0, process), random.words(0, token) }) |changed| {
            try std.testing.expect(changed[half] != ids[half]);
            try std.testing.expectEqual(ids[1 - half], changed[1 - half]);
        }
    }
    const other_start = Random.initFromWords(5, .{ 2, 3 }).words(0, process);
    try std.testing.expect(other_start[0] != ids[0] and other_start[1] != ids[1]);
}

test "a seed consists of the bytes the source gave" {
    const fixed = struct {
        fn fill(buf: []u8) EntropyError!void {
            for (buf, 1..) |*byte, i| byte.* = @intCast(i);
        }
    };
    try std.testing.expectEqual(@as(u64, 0x0807060504030201), seedFrom(fixed.fill));
}

test "a failing random source gives distinct seeds, not a constant" {
    const failing = struct {
        fn fill(_: []u8) EntropyError!void {
            return error.EntropyUnavailable;
        }
    };
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;

    const first = seedFrom(failing.fill);
    const second = seedFrom(failing.fill);
    try std.testing.expect(first != second);
    try std.testing.expect(fork_token.processId() != 0);
}

test "fips-exempt annotation present on trace/span-id PRNG site" {
    const src = @embedFile("id.zig");
    try std.testing.expect(std.mem.indexOf(u8, src, "fips-exempt: non-security — trace/span ID generation") != null);
}
