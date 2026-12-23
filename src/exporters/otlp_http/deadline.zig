// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// One HTTP request that cannot hold the caller past a deadline.
//
// `std.http.Client` in Zig 0.16 has no usable limit: a connect timeout
// panics ("TODO"), and a socket receive timeout is treated as a programming
// error. So the request runs on a thread of its own, and the caller waits for
// it only until the deadline. That covers name lookup, connect, TLS
// handshake, write and read alike, on every system with threads.
//
// The thread shares nothing with the caller except a reference-counted `Job`
// that holds copies of the request, so the caller may free everything,
// including its exporter, while a late thread is still finishing.
//
// On expiry the caller shuts the socket down, which ends a blocked read or
// write. Two cases have no socket to shut down yet or no safe way to do it:
//
//   - A name lookup or connect in progress ends when the system gives up.
//   - On Windows, `Io` offers no call that wakes another thread's socket
//     operation without the risk of blocking the caller as well. The thread
//     ends when the peer closes the connection.
//
// `max_overdue` limits how many such threads can exist.

const std = @import("std");
const builtin = @import("builtin");
const sync = @import("../../internal/sync.zig");

pub const response_capacity: usize = 1024;

/// Threads allowed to outlive their deadline at the same time. Beyond this,
/// requests fail at once instead of starting another one.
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

/// The point in time `timeout_ms` from now.
pub fn after(timeout_ms: u64) std.Io.Timeout {
    const limit: std.Io.Timeout = .{ .duration = .{
        .raw = .fromMilliseconds(std.math.lossyCast(i64, timeout_ms)),
        .clock = .awake,
    } };
    return limit.toDeadline(sync.io());
}

pub fn hasPassed(deadline: std.Io.Timeout) bool {
    const left = deadline.toDurationFromNow(sync.io()) orelse return false;
    return left.raw.nanoseconds <= 0;
}

/// POST `request` and return the response, or `error.Timeout` once `deadline`
/// has passed. Not for single-threaded builds.
pub fn post(request: Request, deadline: std.Io.Timeout) !Response {
    if (hasPassed(deadline)) return error.Timeout;
    if (overdue.load(.acquire) >= max_overdue) return error.Timeout;

    const job = try Job.create(request);
    defer job.release();
    const thread = std.Thread.spawn(.{}, Job.run, .{job}) catch |err| {
        job.release();
        return err;
    };
    thread.detach();

    job.finished.waitTimeout(sync.io(), deadline) catch return job.expire();
    return job.outcome;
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

/// Threads that are past their deadline and have not ended yet.
var overdue: std.atomic.Value(usize) = .init(0);

/// The job the current thread runs, for the `Io` functions replaced below.
threadlocal var current: ?*Job = null;

const Job = struct {
    arena: std.heap.ArenaAllocator,
    /// One for the caller and one for the thread.
    references: std.atomic.Value(u8) = .init(2),
    request: Request,
    vtable: std.Io.VTable,
    finished: std.Io.Event = .unset,

    /// Guards the fields below, and keeps a socket open while it is shut
    /// down: its number could otherwise be in use for something else.
    mutex: sync.Mutex = .{},
    expired: bool = false,
    outcome: anyerror!Response = error.Timeout,
    sockets: [8]?std.Io.net.Socket.Handle = @splat(null),

    fn create(request: Request) !*Job {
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
        var vtable = sync.io().vtable.*;
        vtable.netConnectIp = connect;
        vtable.netClose = close;
        job.* = .{ .arena = arena, .request = copy, .vtable = vtable };
        return job;
    }

    fn release(job: *Job) void {
        if (job.references.fetchSub(1, .acq_rel) > 1) return;
        const arena = job.arena;
        arena.deinit();
    }

    fn run(job: *Job) void {
        defer job.release();
        current = job;
        defer current = null;
        const io: std.Io = .{ .userdata = sync.io().userdata, .vtable = &job.vtable };
        const outcome = fetch(job.arena.allocator(), io, job.request);

        job.mutex.lock();
        defer job.mutex.unlock();
        job.outcome = outcome;
        if (job.expired) _ = overdue.fetchSub(1, .acq_rel);
        job.finished.set(sync.io());
    }

    /// The deadline passed. Returns the outcome after all if it came in just
    /// now, and otherwise makes the thread end soon.
    fn expire(job: *Job) anyerror!Response {
        job.mutex.lock();
        defer job.mutex.unlock();
        if (job.finished.isSet()) return job.outcome;
        job.expired = true;
        _ = overdue.fetchAdd(1, .acq_rel);
        for (job.sockets) |socket| if (socket) |handle| shutdown(handle);
        return error.Timeout;
    }
};

fn shutdown(handle: std.Io.net.Socket.Handle) void {
    if (builtin.os.tag == .windows) return;
    const io = sync.io();
    io.vtable.netShutdown(io.userdata, handle, .both) catch {};
}

/// `Io.VTable.netConnectIp` that tells the job about the new socket.
fn connect(
    userdata: ?*anyopaque,
    address: *const std.Io.net.IpAddress,
    options: std.Io.net.IpAddress.ConnectOptions,
) std.Io.net.IpAddress.ConnectError!std.Io.net.Socket {
    const socket = try sync.io().vtable.netConnectIp(userdata, address, options);
    const job = current.?;
    job.mutex.lock();
    defer job.mutex.unlock();
    for (&job.sockets) |*slot| {
        if (slot.* != null) continue;
        slot.* = socket.handle;
        break;
    }
    // Too late already: what follows fails at once instead of blocking.
    if (job.expired) shutdown(socket.handle);
    return socket;
}

/// `Io.VTable.netClose` that makes the job forget the sockets first.
fn close(userdata: ?*anyopaque, handles: []const std.Io.net.Socket.Handle) void {
    const job = current.?;
    job.mutex.lock();
    defer job.mutex.unlock();
    for (&job.sockets) |*slot| {
        const known = slot.* orelse continue;
        for (handles) |handle| {
            if (handle == known) slot.* = null;
        }
    }
    sync.io().vtable.netClose(userdata, handles);
}

test "a silent server cannot hold the caller, before or during TLS or while writing" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = sync.io();
    // The system completes connections to the listener; nobody serves them.
    var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    // More than the socket buffers hold.
    const large = try allocator.alloc(u8, 32 << 20);
    defer allocator.free(large);
    @memset(large, 'x');

    const cases = [_]struct { scheme: []const u8, body: []const u8 }{
        .{ .scheme = "http", .body = "small" },
        .{ .scheme = "https", .body = "small" },
        .{ .scheme = "http", .body = large },
    };
    for (cases) |case| {
        var buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "{s}://127.0.0.1:{d}/", .{ case.scheme, listener.socket.address.getPort() });
        const outcome = post(.{ .url = url, .headers = &.{}, .body = case.body }, after(300));
        try std.testing.expectError(error.Timeout, outcome);
    }

    if (builtin.os.tag == .windows) return;
    // Shutting the sockets down ends the threads as well.
    const limit = after(120_000);
    while (overdue.load(.acquire) > 0) {
        try std.testing.expect(!hasPassed(limit));
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    }
}

test "a passed deadline sends nothing" {
    const outcome = post(.{ .url = "http://127.0.0.1:9/", .headers = &.{}, .body = "" }, after(0));
    try std.testing.expectError(error.Timeout, outcome);
}
