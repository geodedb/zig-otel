// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// One HTTP request that cannot hold the caller past a deadline.
//
// `std.http.Client` in Zig 0.16 has no usable limit: a connect timeout panics
// ("TODO"), and a socket receive timeout is treated as a programming error.
// So the request runs on a thread of its own with a limited `Io`, and the
// caller waits only until the deadline.
//
// The thread ends at the deadline too:
//
//   - On POSIX systems through `LimitedIo`, whose TCP operations have a limit.
//   - On Windows by canceling the request, which `Io.Threaded` can do there
//     without signals. It also connects to several addresses at once.
//
// Only a name lookup can last longer, until the system gives up. The thread
// shares nothing with the caller except a reference-counted `Job` that holds
// copies of the request, so the caller may free everything meanwhile,
// including its exporter. `Overdue` limits how many such threads an exporter
// can leave behind.

const std = @import("std");
const builtin = @import("builtin");
const sync = @import("../../internal/sync.zig");
const time_limit = @import("../../internal/time_limit.zig");
const LimitedIo = @import("limited_io.zig").LimitedIo;

const log = std.log.scoped(.otel);

pub const response_capacity: usize = 1024;

/// Requests of one exporter that may outlive their deadline at the same time.
/// Beyond this, its requests fail at once instead of starting more threads.
pub const max_overdue: usize = 16;

pub const Request = struct {
    url: []const u8,
    headers: []const std.http.Header,
    body: []const u8,
};

pub const Response = struct {
    status: u16,
    /// Start of the response body, at most `response_capacity` bytes.
    body_buf: [response_capacity]u8,
    body_len: usize,
};

/// Counts the requests of one exporter that outlived their deadline. On the
/// heap and reference-counted, because they can outlive the exporter as well.
pub const Overdue = struct {
    references: std.atomic.Value(usize) = .init(1),
    count: std.atomic.Value(usize) = .init(0),
    reported: std.atomic.Value(bool) = .init(false),

    pub fn create() !*Overdue {
        const self = try std.heap.page_allocator.create(Overdue);
        self.* = .{};
        return self;
    }

    pub fn release(self: *Overdue) void {
        if (self.references.fetchSub(1, .acq_rel) > 1) return;
        std.heap.page_allocator.destroy(self);
    }

    fn atLimit(self: *Overdue) bool {
        if (self.count.load(.acquire) < max_overdue) return false;
        if (!self.reported.swap(true, .monotonic)) log.warn(
            "{d} OTLP/HTTP requests are past their timeout and still looking up their host; dropping telemetry for it until some end",
            .{max_overdue},
        );
        return true;
    }
};

/// How the request's thread ends at the deadline.
const Mechanism = enum {
    limited_io,
    /// Not used on POSIX systems, where it needs a handler for SIGIO.
    cancel,

    const native: Mechanism = if (builtin.os.tag == .windows) .cancel else .limited_io;
};

/// POST `request` and return the response, or `error.Timeout` once `deadline`
/// has passed. Not for single-threaded builds.
pub fn post(overdue: *Overdue, request: Request, deadline: std.Io.Timeout) !Response {
    return postWith(.native, overdue, request, deadline);
}

fn postWith(comptime mechanism: Mechanism, overdue: *Overdue, request: Request, deadline: std.Io.Timeout) !Response {
    if (time_limit.hasPassed(deadline) or overdue.atLimit()) return error.Timeout;

    const job = try Job.create(overdue, request, deadline);
    defer job.release();
    const thread = std.Thread.spawn(.{}, Job.run, .{ job, mechanism }) catch |err| {
        job.release();
        return err;
    };
    thread.detach();

    return if (time_limit.waitUntil(&job.finished, deadline)) job.outcome else job.abandon();
}

/// `post` on the calling thread and without a time limit.
pub fn fetch(allocator: std.mem.Allocator, io: std.Io, request: Request) anyerror!Response {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();

    const result = try client.fetch(.{
        .location = .{ .url = request.url },
        .method = .POST,
        .payload = request.body,
        .extra_headers = request.headers,
        .response_writer = &body.writer,
    });
    const received = body.written();
    var response: Response = .{
        .status = @intFromEnum(result.status),
        .body_buf = undefined,
        .body_len = @min(received.len, response_capacity),
    };
    @memcpy(response.body_buf[0..response.body_len], received[0..response.body_len]);
    return response;
}

const Job = struct {
    arena: std.heap.ArenaAllocator,
    /// One for the caller and one for the thread.
    references: std.atomic.Value(u8) = .init(2),
    overdue: *Overdue,
    request: Request,
    deadline: std.Io.Timeout,
    finished: std.Io.Event = .unset,

    /// Guards the fields below.
    mutex: sync.Mutex = .{},
    abandoned: bool = false,
    outcome: anyerror!Response = error.Timeout,

    fn create(overdue: *Overdue, request: Request, deadline: std.Io.Timeout) !*Job {
        // Not the caller's allocator, which may be gone before the thread is.
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const headers = try a.dupe(std.http.Header, request.headers);
        for (headers) |*header| header.* = .{
            .name = try a.dupe(u8, header.name),
            .value = try a.dupe(u8, header.value),
        };
        const copy: Request = .{
            .url = try a.dupe(u8, request.url),
            .headers = headers,
            .body = try a.dupe(u8, request.body),
        };
        const job = try a.create(Job);
        _ = overdue.references.fetchAdd(1, .monotonic);
        job.* = .{ .arena = arena, .overdue = overdue, .request = copy, .deadline = deadline };
        return job;
    }

    fn release(job: *Job) void {
        if (job.references.fetchSub(1, .acq_rel) > 1) return;
        job.overdue.release();
        const arena = job.arena;
        arena.deinit();
    }

    fn run(job: *Job, comptime mechanism: Mechanism) void {
        defer job.release();
        const outcome = switch (mechanism) {
            .limited_io => job.fetchLimited(),
            .cancel => job.fetchCancelable(),
        };

        job.mutex.lock();
        defer job.mutex.unlock();
        // An operation that ran out of time fails with the error of its layer.
        job.outcome = outcome catch |err| if (time_limit.hasPassed(job.deadline)) error.Timeout else err;
        if (job.abandoned) _ = job.overdue.count.fetchSub(1, .acq_rel);
        job.finished.set(sync.io());
    }

    /// The caller gives up. Returns the outcome after all if it came in just
    /// now.
    fn abandon(job: *Job) anyerror!Response {
        job.mutex.lock();
        defer job.mutex.unlock();
        if (job.finished.isSet()) return job.outcome;
        job.abandoned = true;
        _ = job.overdue.count.fetchAdd(1, .acq_rel);
        return error.Timeout;
    }

    fn fetchLimited(job: *Job) anyerror!Response {
        var limited: LimitedIo = .init(job.deadline);
        defer limited.deinit();
        return fetch(job.arena.allocator(), limited.io(), job.request);
    }

    fn fetchCancelable(job: *Job) anyerror!Response {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{ .async_limit = .unlimited });
        defer threaded.deinit();
        const io = threaded.io();
        var fetched: std.Io.Event = .unset;
        var request = try io.concurrent(fetchAndSet, .{ job, io, &fetched });
        _ = time_limit.waitUntil(&fetched, job.deadline);
        // Has no effect on a request that is complete.
        return request.cancel(io);
    }

    fn fetchAndSet(job: *Job, io: std.Io, fetched: *std.Io.Event) anyerror!Response {
        defer fetched.set(sync.io());
        return fetch(job.arena.allocator(), io, job.request);
    }
};

const testing_mechanisms: []const Mechanism = if (builtin.os.tag == .windows) &.{.cancel} else &.{ .limited_io, .cancel };

/// Accepts connections in the system only; nobody serves them.
const SilentServer = struct {
    listener: std.Io.net.Server,
    url_buf: [64]u8 = undefined,

    fn init() !SilentServer {
        var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        return .{ .listener = try address.listen(sync.io(), .{}) };
    }

    fn url(self: *SilentServer, scheme: []const u8) ![]const u8 {
        return std.fmt.bufPrint(&self.url_buf, "{s}://127.0.0.1:{d}/", .{ scheme, self.listener.socket.address.getPort() });
    }
};

/// Wait until no request refers to `overdue` any more.
fn expectAllEnded(overdue: *Overdue) !void {
    const limit = time_limit.after(120_000);
    while (overdue.references.load(.acquire) > 1) {
        try std.testing.expect(!time_limit.hasPassed(limit));
        try std.Io.sleep(sync.io(), .fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(0, overdue.count.load(.acquire));
}

test "a silent server cannot hold the caller or the thread, before or during TLS or while writing" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var server = try SilentServer.init();
    defer server.listener.deinit(sync.io());
    // More than the socket buffers hold.
    const large = try allocator.alloc(u8, 32 << 20);
    defer allocator.free(large);
    @memset(large, 'x');

    const cases = [_]struct { scheme: []const u8, body: []const u8 }{
        .{ .scheme = "http", .body = "small" },
        .{ .scheme = "https", .body = "small" },
        .{ .scheme = "http", .body = large },
    };
    inline for (testing_mechanisms) |mechanism| {
        const overdue = try Overdue.create();
        defer overdue.release();
        for (cases) |case| {
            const request: Request = .{ .url = try server.url(case.scheme), .headers = &.{}, .body = case.body };
            try std.testing.expectError(error.Timeout, postWith(mechanism, overdue, request, time_limit.after(300)));
        }
        try expectAllEnded(overdue);
    }
}

/// Sends SIGUSR1 to one thread again and again.
const Interrupter = struct {
    target: std.Thread.Id,
    stop: std.atomic.Value(bool) = .init(false),

    fn ignore(_: std.posix.SIG) callconv(.c) void {}

    fn run(self: *Interrupter) void {
        const linux = std.os.linux;
        while (!self.stop.load(.acquire)) {
            _ = linux.tgkill(linux.getpid(), @bitCast(self.target), .USR1);
            std.Io.sleep(sync.io(), .fromMilliseconds(10), .awake) catch {};
        }
    }
};

test "signals do not end the wait before the deadline" {
    if (builtin.os.tag != .linux or builtin.single_threaded) return error.SkipZigTest;
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = Interrupter.ignore },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var previous: std.posix.Sigaction = undefined;
    std.posix.sigaction(.USR1, &action, &previous);
    defer std.posix.sigaction(.USR1, &previous, null);
    var interrupter: Interrupter = .{ .target = std.Thread.getCurrentId() };
    const thread = try std.Thread.spawn(.{}, Interrupter.run, .{&interrupter});
    defer {
        interrupter.stop.store(true, .release);
        thread.join();
    }

    var server = try SilentServer.init();
    defer server.listener.deinit(sync.io());
    const overdue = try Overdue.create();
    defer overdue.release();
    const deadline = time_limit.after(500);
    const request: Request = .{ .url = try server.url("http"), .headers = &.{}, .body = "" };
    try std.testing.expectError(error.Timeout, post(overdue, request, deadline));
    try std.testing.expect(time_limit.hasPassed(deadline));
}

test "overdue requests of one exporter do not stop another" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const io = sync.io();
    var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    const port = listener.socket.address.getPort();
    listener.deinit(io);
    var url_buf: [64]u8 = undefined;
    const request: Request = .{
        .url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port}),
        .headers = &.{},
        .body = "",
    };

    const stuck = try Overdue.create();
    defer stuck.release();
    stuck.count.store(max_overdue, .release);
    // Reported already, to keep the test output clean.
    stuck.reported.store(true, .release);
    const other = try Overdue.create();
    defer other.release();
    try std.testing.expectError(error.Timeout, post(stuck, request, time_limit.after(60_000)));
    try std.testing.expectError(error.ConnectionRefused, post(other, request, time_limit.after(60_000)));
}

test "a passed deadline sends nothing" {
    const overdue = try Overdue.create();
    defer overdue.release();
    const request: Request = .{ .url = "http://127.0.0.1:9/", .headers = &.{}, .body = "" };
    try std.testing.expectError(error.Timeout, post(overdue, request, time_limit.after(0)));
}
