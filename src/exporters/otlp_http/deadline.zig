// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// One HTTP request that cannot hold the caller past a deadline.
//
// Deadlines of an export, from the outside in. Each is a limit of the thread
// (`internal/time_limit.zig`), so the earliest one is in force:
//
//   forceFlush(timeout)   sets a limit for its own thread.
//   shutdown              brings forward the `Deadline` of its processor or
//                         metric reader. Every thread that exports for them
//                         follows it: the caller of forceFlush, the thread
//                         that ended a span, the workers and the timer of the
//                         pool, the thread of the reader.
//   exportSignal          adds the timeout of the exporter, for all attempts
//                         and the pauses between them.
//   post (this file)      runs one attempt on a thread of its own and waits
//                         for it within these limits. When it gives up, it
//                         brings forward the `Deadline` of the job.
//   LimitedIo, cancel     follow the job's deadline on the request's thread
//                         and end connect, TLS, writing and reading.
//
// Only the threads that export differ with and without the thread pool.
//
// Ownership: a queue owns its spans until an export takes a batch, and the
// export gives them back to the provider when it ends, sent or not. Shutdown
// therefore stops the timer and the workers, waits for the other threads that
// may export, and drops what is left in the queue. After that no thread uses
// the exporter or these spans. Threads whose span was dropped may still be in
// the processor; only its `deinit` waits for them.
//
// This wait has no limit of its own: it is short because this exporter ends
// at the deadline. With an exporter that does not, shutdown lasts as long as
// the export, and nothing is freed before. Threads that enter the processor
// during or after `deinit` are not covered; the program has to prevent that.
//
// The thread of a request is the exception, because a name lookup cannot be
// interrupted. It shares nothing with the caller but a reference-counted
// `Job` with copies of the request, so the caller may free everything
// meanwhile, including its exporter. `Overdue` limits how many such threads
// an exporter can leave behind.
//
// The request needs a thread because `std.http.Client` in Zig 0.16 has no
// usable limit: a connect timeout panics ("TODO"), and a socket receive
// timeout is treated as a programming error. `LimitedIo` ends it on POSIX
// systems; on Windows it is canceled, which `Io.Threaded` can do there
// without signals. That also connects to several addresses at once.

const std = @import("std");
const builtin = @import("builtin");
const sync = @import("../../internal/sync.zig");
const time_limit = @import("../../internal/time_limit.zig");
const LimitedIo = @import("limited_io.zig").LimitedIo;

const testing_server = @import("testing_server.zig");
const ScriptedServer = testing_server.ScriptedServer;

const log = std.log.scoped(.otel);

pub const response_capacity: usize = 1024;

/// Requests of one exporter that may outlive their deadline at the same time.
/// Beyond this, its requests fail at once instead of starting more threads.
pub const max_overdue: usize = 16;

pub const Request = struct {
    url: []const u8,
    headers: []const std.http.Header,
    body: []const u8,
    /// How much of the response body to keep.
    response_limit: usize = response_capacity,
};

pub const Response = struct {
    status: u16,
    /// Start of the response body, at most `response_limit` bytes. Less if
    /// the connection broke, which does not change what the status says.
    body: []const u8 = &.{},
    body_failed: bool = false,

    fn readBody(self: *Response, buf: []u8, reader: *std.Io.Reader) void {
        var writer: std.Io.Writer = .fixed(buf);
        while (writer.end < writer.buffer.len) {
            _ = reader.stream(&writer, .limited(writer.buffer.len - writer.end)) catch |err| {
                self.body_failed = err != error.EndOfStream;
                break;
            };
        }
        self.body = writer.buffered();
    }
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

/// POST `request` and return the response, or `error.Timeout` once the limit
/// of the calling thread has passed. The response body belongs to the caller.
/// Not for single-threaded builds.
pub fn post(allocator: std.mem.Allocator, overdue: *Overdue, request: Request) !Response {
    return postWith(.native, allocator, overdue, request);
}

fn postWith(comptime mechanism: Mechanism, allocator: std.mem.Allocator, overdue: *Overdue, request: Request) !Response {
    if (time_limit.hasPassed(time_limit.current()) or overdue.atLimit()) return error.Timeout;

    const job = try Job.create(overdue, request);
    defer job.release();
    const thread = std.Thread.spawn(.{}, Job.run, .{ job, mechanism }) catch |err| {
        job.release();
        return err;
    };
    thread.detach();

    var response = try if (time_limit.waitUntil(&job.finished, .none)) job.outcome else job.abandon();
    // The original goes with the job. The status counts without it, too.
    response.body = allocator.dupe(u8, response.body) catch &.{};
    return response;
}

/// `post` on the calling thread and without a time limit. `allocator` is an
/// arena: the response body is only a part of what was allocated.
///
/// Not `std.http.Client.fetch`: that panics when the response body cannot be
/// read, and reads a body of any size.
pub fn fetch(allocator: std.mem.Allocator, io: std.Io, request: Request) anyerror!Response {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var req = try client.request(.POST, try std.Uri.parse(request.url), .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
        .extra_headers = request.headers,
    });
    defer req.deinit();
    const connection = req.connection.?;
    connection.closing = true;
    send(&req, request.body) catch |err| {
        const cause = connection.stream_writer.err orelse return err;
        // The time is up, and reading could not be canceled again.
        if (cause == error.Canceled) return cause;
        // A server may answer and close before it has read everything.
        return receive(allocator, &req, request.response_limit) catch cause;
    };
    return receive(allocator, &req, request.response_limit) catch |err| switch (err) {
        error.ReadFailed => readError(connection) orelse err,
        else => err,
    };
}

/// Why reading failed. When the socket is fine, TLS found the reason, such as
/// a connection that ended within a record.
fn readError(connection: *const std.http.Client.Connection) ?anyerror {
    // Not `getReadError` alone, which panics when there is no reason.
    if (connection.stream_reader.err) |err| return err;
    return if (connection.protocol == .tls) connection.getReadError() else null;
}

fn send(req: *std.http.Client.Request, payload: []const u8) !void {
    req.transfer_encoding = .{ .content_length = payload.len };
    var body = try req.sendBodyUnflushed(&.{});
    try body.writer.writeAll(payload);
    try body.end();
    try req.connection.?.flush();
}

/// Not `Request.receiveHead`: that returns interim responses, and fails when
/// it does not know the content encoding.
fn receive(allocator: std.mem.Allocator, req: *std.http.Client.Request, limit: usize) anyerror!Response {
    while (true) {
        const bytes = try req.reader.receiveHead();
        const head = std.http.Client.Response.Head.parse(bytes) catch |err| switch (err) {
            // The status line was valid, and it is what matters.
            error.HttpContentEncodingUnsupported => return .{ .status = try std.fmt.parseInt(u16, bytes[9..12], 10) },
            else => return err,
        };
        if (head.status.class() == .informational) continue;
        var response: Response = .{ .status = @intFromEnum(head.status) };
        // These two never have a body, whatever the header says.
        if (head.status == .no_content or head.status == .not_modified) return response;
        var transfer_buf: [64]u8 = undefined;
        const buf = allocator.alloc(u8, limit) catch return response;
        response.readBody(buf, req.reader.bodyReader(&transfer_buf, head.transfer_encoding, head.content_length));
        return response;
    }
}

const Job = struct {
    arena: std.heap.ArenaAllocator,
    /// One for the caller and one for the thread.
    references: std.atomic.Value(u8) = .init(2),
    overdue: *Overdue,
    request: Request,
    /// The caller's limit. The caller brings it forward when it gives up.
    deadline: time_limit.Deadline,
    finished: std.Io.Event = .unset,

    /// Guards the fields below.
    mutex: sync.Mutex = .{},
    abandoned: bool = false,
    outcome: anyerror!Response = error.Timeout,

    fn create(overdue: *Overdue, request: Request) !*Job {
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
            .response_limit = request.response_limit,
        };
        const job = try a.create(Job);
        _ = overdue.references.fetchAdd(1, .monotonic);
        job.* = .{ .arena = arena, .overdue = overdue, .request = copy, .deadline = .init(time_limit.current()) };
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
        const scope = time_limit.follow(&job.deadline);
        defer scope.end();
        const outcome = switch (mechanism) {
            .limited_io => job.fetchLimited(),
            .cancel => job.fetchCancelable(),
        };

        job.mutex.lock();
        defer job.mutex.unlock();
        // An operation that ran out of time fails with the error of its layer.
        const failed = if (outcome) |response| response.body_failed else |_| true;
        job.outcome = if (failed and time_limit.hasPassed(time_limit.current())) error.Timeout else outcome;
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
        job.deadline.shorten(time_limit.after(0));
        _ = job.overdue.count.fetchAdd(1, .acq_rel);
        return error.Timeout;
    }

    fn fetchLimited(job: *Job) anyerror!Response {
        var limited: LimitedIo = .init();
        defer limited.deinit();
        return fetch(job.arena.allocator(), limited.io(), job.request);
    }

    fn fetchCancelable(job: *Job) anyerror!Response {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{ .async_limit = .unlimited });
        defer threaded.deinit();
        const io = threaded.io();
        var fetched: std.Io.Event = .unset;
        var request = try io.concurrent(fetchAndSet, .{ job, io, &fetched });
        _ = time_limit.waitUntil(&fetched, .none);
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
    // Shorter than a build waits for a test, so that a request that does not
    // end is a failure and not a hang.
    const limit = time_limit.after(30_000);
    while (overdue.references.load(.acquire) > 1) {
        try std.testing.expect(!time_limit.hasPassed(limit));
        try std.Io.sleep(sync.io(), .fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(0, overdue.count.load(.acquire));
}

fn postTo(comptime mechanism: Mechanism, overdue: *Overdue, server: *ScriptedServer, timeout_ms: u64) !Response {
    const request: Request = .{ .url = try server.url(), .headers = &.{}, .body = testing_server.request_body };
    return postWithin(mechanism, overdue, request, timeout_ms);
}

fn postWithin(comptime mechanism: Mechanism, overdue: *Overdue, request: Request, timeout_ms: u64) !Response {
    const scope = time_limit.start(timeout_ms);
    defer scope.end();
    return postWith(mechanism, std.testing.allocator, overdue, request);
}

test "the test server ends without a client" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var server = try ScriptedServer.init("", .hold);
    try server.start();
    server.deinit();
}

test "a response body that stalls ends the request at its deadline" {
    if (builtin.single_threaded) return error.SkipZigTest;
    inline for (testing_mechanisms) |mechanism| {
        const overdue = try Overdue.create();
        defer overdue.release();
        var server = try ScriptedServer.init("HTTP/1.1 200 OK\r\ncontent-length: 100\r\n\r\nhello", .hold);
        try server.start();
        defer server.deinit();
        try std.testing.expectError(error.Timeout, postTo(mechanism, overdue, &server, 500));
        try expectAllEnded(overdue);
    }
}

test "the status counts when the response body is cut off or invalid" {
    if (builtin.single_threaded or builtin.os.tag == .windows) return error.SkipZigTest;
    const cases = [_]struct { head: []const u8, body: []const u8 = "hello", received: []const u8 = "hello", then: ScriptedServer.Then }{
        .{ .head = "content-length: 100", .then = .close },
        .{ .head = "content-length: 100", .then = .reset },
        .{ .head = "transfer-encoding: chunked", .body = "??\r\nhello\r\n", .received = "", .then = .close },
        .{ .head = "content-length: 5\r\ncontent-encoding: gzip", .then = .close },
        .{ .head = "content-length: 5\r\ncontent-encoding: zstd", .then = .close },
    };
    const overdue = try Overdue.create();
    defer overdue.release();
    for (cases) |case| {
        var buf: [256]u8 = undefined;
        const answer = try std.fmt.bufPrint(&buf, "HTTP/1.1 503 no\r\n{s}\r\n\r\n{s}", .{ case.head, case.body });
        var server = try ScriptedServer.init(answer, case.then);
        try server.start();
        defer server.deinit();
        const response = try postTo(.native, overdue, &server, 60_000);
        defer std.testing.allocator.free(response.body);
        try std.testing.expectEqual(503, response.status);
        try std.testing.expectEqualStrings(case.received, response.body);
    }
}

test "the final status counts, with or without a body" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const cases = [_]struct { status: u16, answer: []const u8, body: []const u8 = "" }{
        // The connection stays open, so waiting for a body would not end.
        .{ .status = 204, .answer = "HTTP/1.1 204 No Content\r\n\r\n" },
        .{ .status = 304, .answer = "HTTP/1.1 304 Not Modified\r\ncontent-length: 5\r\n\r\n" },
        .{ .status = 200, .answer = "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nlink: </a>\r\n\r\nHTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nhello", .body = "hello" },
        // Encodings that std does not know.
        .{ .status = 200, .answer = "HTTP/1.1 200 OK\r\ncontent-encoding: br\r\ncontent-length: 5\r\n\r\nhello" },
        .{ .status = 503, .answer = "HTTP/1.1 503 no\r\ncontent-encoding: br\r\ncontent-length: 5\r\n\r\nhello" },
    };
    const overdue = try Overdue.create();
    defer overdue.release();
    for (cases) |case| {
        var server = try ScriptedServer.init(case.answer, .hold);
        try server.start();
        defer server.deinit();
        const response = try postTo(.native, overdue, &server, 20_000);
        defer std.testing.allocator.free(response.body);
        try std.testing.expectEqual(case.status, response.status);
        try std.testing.expect(!response.body_failed);
        try std.testing.expectEqualStrings(case.body, response.body);
    }
}

test "an answer that comes before the request is complete counts" {
    // Elsewhere the reset that follows may discard it.
    if (builtin.single_threaded or builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    // More than the socket buffers hold.
    const large = try allocator.alloc(u8, 32 << 20);
    defer allocator.free(large);
    @memset(large, 'x');
    inline for (testing_mechanisms) |mechanism| {
        const overdue = try Overdue.create();
        defer overdue.release();
        var server = try ScriptedServer.init("HTTP/1.1 503 busy\r\ncontent-length: 0\r\n\r\n", .answer_early);
        try server.start();
        defer server.deinit();
        const response = try postWithin(mechanism, overdue, .{ .url = try server.url(), .headers = &.{}, .body = large }, 20_000);
        try std.testing.expectEqual(503, response.status);
        try expectAllEnded(overdue);
    }
}

test "a connection that ends without an answer is worth a retry" {
    if (builtin.single_threaded or builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const large = try allocator.alloc(u8, 32 << 20);
    defer allocator.free(large);
    @memset(large, 'x');
    const cases = [_]struct { body: []const u8 = testing_server.request_body, answer: []const u8 = "", then: ScriptedServer.Then }{
        // Before, and after the request is complete.
        .{ .body = large, .then = .answer_early },
        .{ .then = .reset },
        .{ .then = .close },
        // Within the header of the answer.
        .{ .answer = "HTTP/1.1 200 OK\r\ncontent-", .then = .close },
    };
    inline for (testing_mechanisms) |mechanism| {
        const overdue = try Overdue.create();
        defer overdue.release();
        for (cases) |case| {
            var server = try ScriptedServer.init(case.answer, case.then);
            try server.start();
            defer server.deinit();
            const request: Request = .{ .url = try server.url(), .headers = &.{}, .body = case.body };
            if (postWithin(mechanism, overdue, request, 20_000)) |_| return error.TestUnexpectedResult else |err| {
                errdefer std.debug.print("{t}\n", .{err});
                try std.testing.expect(@import("transport.zig").isRetryableTransportError(err));
            }
        }
    }
}

test "only the start of an endless response is read" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const overdue = try Overdue.create();
    defer overdue.release();
    for ([_]usize{ response_capacity, 5000 }) |limit| {
        var server = try ScriptedServer.init("HTTP/1.1 200 OK\r\nconnection: close\r\n\r\n", .flood);
        try server.start();
        defer server.deinit();
        const request: Request = .{ .url = try server.url(), .headers = &.{}, .body = testing_server.request_body, .response_limit = limit };
        const response = try postWithin(.native, overdue, request, 60_000);
        defer std.testing.allocator.free(response.body);
        try std.testing.expectEqual(200, response.status);
        try std.testing.expectEqual(limit, response.body.len);
    }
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
            try std.testing.expectError(error.Timeout, postWithin(mechanism, overdue, request, 300));
        }
        try expectAllEnded(overdue);
    }
}

test "a request ends soon after its caller gave up" {
    if (builtin.single_threaded) return error.SkipZigTest;
    var server = try SilentServer.init();
    defer server.listener.deinit(sync.io());
    const overdue = try Overdue.create();
    defer overdue.release();
    var deadline: time_limit.Deadline = .{};
    const scope = time_limit.follow(&deadline);
    defer scope.end();
    const Shutdown = struct {
        fn run(shared: *time_limit.Deadline) void {
            _ = time_limit.sleep(100 * std.time.ns_per_ms);
            shared.shorten(time_limit.after(0));
        }
    };
    // The request starts without any limit.
    const thread = try std.Thread.spawn(.{}, Shutdown.run, .{&deadline});
    defer thread.join();
    const request: Request = .{ .url = try server.url("http"), .headers = &.{}, .body = "" };
    try std.testing.expectError(error.Timeout, post(std.testing.allocator, overdue, request));
    try expectAllEnded(overdue);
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
    const request: Request = .{ .url = try server.url("http"), .headers = &.{}, .body = "" };
    // The wait of the caller, and then the request itself on this thread.
    for ([_]bool{ true, false }) |posted| {
        const scope = time_limit.start(300);
        defer scope.end();
        if (posted) {
            try std.testing.expectError(error.Timeout, post(std.testing.allocator, overdue, request));
        } else {
            const job = try Job.create(overdue, request);
            defer job.release();
            defer job.release();
            try std.testing.expect(std.meta.isError(job.fetchLimited()));
        }
        try std.testing.expect(time_limit.hasPassed(time_limit.current()));
    }
}

test "a server that sends byte by byte cannot keep the request going" {
    if (builtin.single_threaded) return error.SkipZigTest;
    inline for (testing_mechanisms) |mechanism| {
        const overdue = try Overdue.create();
        defer overdue.release();
        // Never a complete header, and always something to read.
        var server = try ScriptedServer.init("x", .drip);
        try server.start();
        defer server.deinit();
        try std.testing.expectError(error.Timeout, postTo(mechanism, overdue, &server, 300));
        try expectAllEnded(overdue);
    }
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
    try std.testing.expectError(error.Timeout, postWithin(.native, stuck, request, 60_000));
    try std.testing.expectError(error.ConnectionRefused, postWithin(.native, other, request, 60_000));
}

test "a passed deadline sends nothing" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const overdue = try Overdue.create();
    defer overdue.release();
    const request: Request = .{ .url = "http://127.0.0.1:9/", .headers = &.{}, .body = "" };
    try std.testing.expectError(error.Timeout, postWithin(.native, overdue, request, 0));
}
