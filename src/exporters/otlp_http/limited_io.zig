// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// An `Io` for POSIX systems whose TCP operations end at the time limit of the
// calling thread (`internal/time_limit.zig`).
//
// `Io.Threaded` in Zig 0.16 has no timeout for connect, read or write. It can
// cancel them, but by sending SIGIO, which needs a signal handler for the
// whole process that a library should not install. So this replaces those
// operations with non-blocking ones that wait with `poll`.
//
// Connecting also differs: `Io.Threaded` without threads of its own tries the
// addresses of a host one after another, and one that does not answer uses up
// all the time. Here the attempts overlap, as in RFC 8305: the next address
// follows after 250 ms, or at once when an attempt fails, and the first
// connection wins.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const net = std.Io.net;
const Threaded = std.Io.Threaded;
const time_limit = @import("../../internal/time_limit.zig");
const sync = @import("../../internal/sync.zig");

const attempt_delay_ms = 250;
/// Addresses of a host that are tried; the others are ignored.
const max_addresses = 16;

/// Must not move after `io` was called.
pub const LimitedIo = struct {
    threaded: Threaded = .init_single_threaded,
    vtable: std.Io.VTable,
    /// Set by `lookup` for the `connect` that follows it.
    connected: ?net.IpAddress.ConnectError!net.Socket = null,

    pub fn init() LimitedIo {
        var vtable = sync.io().vtable.*;
        vtable.netLookup = lookup;
        vtable.netConnectIp = connect;
        vtable.netRead = read;
        vtable.netWrite = write;
        return .{ .vtable = vtable };
    }

    pub fn deinit(self: *LimitedIo) void {
        if (self.connected) |result| {
            if (result) |socket| closeSocket(socket.handle) else |_| {}
        }
        self.threaded.deinit();
    }

    pub fn io(self: *LimitedIo) std.Io {
        return .{ .userdata = &self.threaded, .vtable = &self.vtable };
    }

    fn from(userdata: ?*anyopaque) *LimitedIo {
        const threaded: *Threaded = @ptrCast(@alignCast(userdata));
        return @alignCast(@fieldParentPtr("threaded", threaded));
    }
};

/// `Io.VTable.netLookup` that connects as well, because only here all
/// addresses are known. It returns the address that answered first.
fn lookup(
    userdata: ?*anyopaque,
    host: net.HostName,
    resolved: *std.Io.Queue(net.HostName.LookupResult),
    options: net.HostName.LookupOptions,
) net.HostName.LookupError!void {
    const self = LimitedIo.from(userdata);
    const io = self.threaded.io();
    defer resolved.close(io);

    var addresses: [max_addresses]net.IpAddress = undefined;
    const len = try collect(io.vtable.netLookup, userdata, host, options, &addresses);
    if (len == 0) return;
    self.connected = connectFirst(addresses[0..len]);
    resolved.putOneUncancelable(io, .{ .address = addresses[0] }) catch |err| switch (err) {
        error.Closed => unreachable, // Only closed by this function.
    };
}

/// Look up `host` and store the first addresses. Returns their number.
fn collect(
    netLookup: @FieldType(std.Io.VTable, "netLookup"),
    userdata: ?*anyopaque,
    host: net.HostName,
    options: net.HostName.LookupOptions,
    addresses: *[max_addresses]net.IpAddress,
) net.HostName.LookupError!usize {
    var buffer: [2 * max_addresses]net.HostName.LookupResult = undefined;
    var found: std.Io.Queue(net.HostName.LookupResult) = .init(&buffer);
    // The lookup blocks while the queue is full, and `/etc/hosts` may list any
    // number of addresses, so another thread empties it meanwhile.
    var len: usize = 0;
    const taker = std.Thread.spawn(.{}, takeAddresses, .{ &found, addresses, &len }) catch return error.SystemResources;
    const looked_up = netLookup(userdata, host, &found, options);
    // The lookup has closed the queue, so this ends.
    taker.join();
    try looked_up;
    return len;
}

fn takeAddresses(
    found: *std.Io.Queue(net.HostName.LookupResult),
    addresses: *[max_addresses]net.IpAddress,
    len: *usize,
) void {
    while (found.getOneUncancelable(sync.io())) |result| switch (result) {
        .canonical_name => {},
        .address => |address| if (len.* < addresses.len) {
            addresses[len.*] = address;
            len.* += 1;
        },
    } else |err| switch (err) {
        error.Closed => {},
    }
}

/// `Io.VTable.netConnectIp`
fn connect(
    userdata: ?*anyopaque,
    address: *const net.IpAddress,
    _: net.IpAddress.ConnectOptions,
) net.IpAddress.ConnectError!net.Socket {
    const self = LimitedIo.from(userdata);
    if (self.connected) |result| {
        self.connected = null;
        return result;
    }
    return connectFirst(&.{address.*});
}

/// Connect to whichever of `addresses` answers first.
fn connectFirst(addresses: []const net.IpAddress) net.IpAddress.ConnectError!net.Socket {
    std.debug.assert(addresses.len > 0 and addresses.len <= max_addresses);
    var attempts: [max_addresses]posix.pollfd = undefined;
    var started: usize = 0;
    var active: usize = 0;
    var next_start: std.Io.Timeout = .none;
    var failure: net.IpAddress.ConnectError = error.Timeout;
    defer for (attempts[0..started]) |attempt| {
        if (attempt.fd >= 0) closeSocket(attempt.fd);
    };

    while (true) {
        if (started < addresses.len and (active == 0 or time_limit.hasPassed(next_start))) {
            // `poll` ignores negative descriptors.
            attempts[started] = .{ .fd = -1, .events = posix.POLL.OUT, .revents = 0 };
            started += 1;
            if (startConnect(&addresses[started - 1])) |fd| {
                attempts[started - 1].fd = fd;
                active += 1;
                next_start = time_limit.after(attempt_delay_ms);
            } else |err| failure = err;
        }
        if (active == 0) {
            if (started == addresses.len) return failure;
            continue;
        }

        try pollUntil(attempts[0..started], if (started < addresses.len) next_start else .none);
        for (attempts[0..started], addresses[0..started]) |*attempt, address| {
            if (attempt.fd < 0 or attempt.revents == 0) continue;
            const fd = attempt.fd;
            attempt.fd = -1;
            if (finishConnect(fd)) {
                return .{ .handle = fd, .address = address };
            } else |err| {
                closeSocket(fd);
                active -= 1;
                failure = err;
            }
        }
        if (time_limit.hasPassed(time_limit.current())) return error.Timeout;
    }
}

/// Create a non-blocking socket and begin to connect it.
fn startConnect(address: *const net.IpAddress) net.IpAddress.ConnectError!posix.socket_t {
    // Darwin has no flags for `socket`.
    const flags_supported = !builtin.os.tag.isDarwin();
    const flags: u32 = if (flags_supported) posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK else 0;
    const rc = posix.system.socket(Threaded.posixAddressFamily(address), posix.SOCK.STREAM | flags, posix.IPPROTO.TCP);
    switch (posix.errno(rc)) {
        .SUCCESS => {},
        .AFNOSUPPORT => return error.AddressFamilyUnsupported,
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => return error.SystemResources,
        else => |err| return posix.unexpectedErrno(err),
    }
    const fd: posix.socket_t = @intCast(rc);
    errdefer closeSocket(fd);
    if (!flags_supported) {
        const nonblocking: usize = 1 << @bitOffsetOf(posix.O, "NONBLOCK");
        // A new socket has no other status flags to keep.
        if (posix.errno(posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC))) != .SUCCESS or
            posix.errno(posix.system.fcntl(fd, posix.F.SETFL, nonblocking)) != .SUCCESS) return error.Unexpected;
    }

    var storage: Threaded.PosixAddress = undefined;
    const len = Threaded.addressToPosix(address, &storage);
    switch (posix.errno(posix.system.connect(fd, &storage.any, len))) {
        // After an interruption the attempt goes on in the background.
        .SUCCESS, .INPROGRESS, .INTR => return fd,
        else => |err| return connectError(err),
    }
}

/// The outcome of an attempt once `poll` reports the socket.
fn finishConnect(fd: posix.socket_t) net.IpAddress.ConnectError!void {
    var code: c_int = 0;
    var len: posix.socklen_t = @sizeOf(c_int);
    switch (posix.errno(posix.system.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, @ptrCast(&code), &len))) {
        .SUCCESS => {},
        else => |err| return posix.unexpectedErrno(err),
    }
    if (code != 0) return connectError(@enumFromInt(code));
}

fn connectError(err: posix.E) net.IpAddress.ConnectError {
    return switch (err) {
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET, .CONNABORTED => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .NETDOWN => error.NetworkDown,
        .TIMEDOUT => error.Timeout,
        .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .ACCES, .PERM => error.AccessDenied,
        .NOBUFS, .NOMEM => error.SystemResources,
        else => posix.unexpectedErrno(err),
    };
}

/// Wait until one of `fds` is ready or `wake` or the time limit passes. May
/// return earlier. Without events, `revents` is 0.
fn pollUntil(fds: []posix.pollfd, wake: std.Io.Timeout) error{ SystemResources, Unexpected }!void {
    const next = time_limit.nextCheck(time_limit.earliest(wake, time_limit.current()));
    const timeout = std.math.lossyCast(i32, time_limit.remainingMs(next));
    switch (posix.errno(posix.system.poll(fds.ptr, @intCast(fds.len), timeout))) {
        .SUCCESS => {},
        .INTR => for (fds) |*fd| {
            fd.revents = 0;
        },
        .NOMEM => return error.SystemResources,
        else => |err| return posix.unexpectedErrno(err),
    }
}

fn waitReady(fd: posix.socket_t, events: i16) error{ Timeout, SystemResources, Unexpected }!void {
    var fds = [1]posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    while (true) {
        try pollUntil(&fds, .none);
        if (fds[0].revents != 0) return;
        if (time_limit.hasPassed(time_limit.current())) return error.Timeout;
    }
}

/// `Io.VTable.netRead`. Fills the first buffer only, which is allowed.
fn read(_: ?*anyopaque, fd: net.Socket.Handle, data: [][]u8) net.Stream.Reader.Error!usize {
    const buf = for (data) |buf| {
        if (buf.len > 0) break buf;
    } else return 0;
    while (true) {
        // First, so that a server sending byte by byte cannot go on for ever.
        if (time_limit.hasPassed(time_limit.current())) return error.Timeout;
        const rc = posix.system.recvfrom(fd, buf.ptr, buf.len, 0, null, null);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => {},
            .AGAIN => try waitReady(fd, posix.POLL.IN),
            .CONNRESET => return error.ConnectionResetByPeer,
            .TIMEDOUT => return error.Timeout,
            .NOTCONN => return error.SocketUnconnected,
            .NOBUFS, .NOMEM => return error.SystemResources,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

/// `Io.VTable.netWrite`. Sends the last buffer at most once, however often it
/// is to be repeated; the caller continues from the returned length.
fn write(
    _: ?*anyopaque,
    fd: net.Socket.Handle,
    header: []const u8,
    data: []const []const u8,
    splat: usize,
) net.Stream.Writer.Error!usize {
    var vectors: [8]posix.iovec_const = undefined;
    var len: usize = 0;
    append(&vectors, &len, header);
    for (data[0 .. data.len - 1]) |bytes| append(&vectors, &len, bytes);
    if (splat > 0) append(&vectors, &len, data[data.len - 1]);
    if (len == 0) return 0;
    const message: posix.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &vectors,
        .iovlen = @intCast(len),
        .control = null,
        .controllen = 0,
        .flags = 0,
    };
    // Writers have no `error.Timeout`; `deadline.zig` checks the time itself.
    const timeout_error = error.ConnectionResetByPeer;
    while (true) {
        if (time_limit.hasPassed(time_limit.current())) return timeout_error;
        const rc = posix.system.sendmsg(fd, &message, posix.MSG.NOSIGNAL);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => {},
            .AGAIN => waitReady(fd, posix.POLL.OUT) catch |err| switch (err) {
                error.Timeout => return timeout_error,
                else => |e| return e,
            },
            .CONNRESET => return error.ConnectionResetByPeer,
            .PIPE, .NOTCONN => return error.SocketUnconnected,
            .HOSTUNREACH => return error.HostUnreachable,
            .NETUNREACH => return error.NetworkUnreachable,
            .NETDOWN => return error.NetworkDown,
            .NOBUFS, .NOMEM => return error.SystemResources,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

fn append(vectors: *[8]posix.iovec_const, len: *usize, bytes: []const u8) void {
    if (bytes.len == 0 or len.* == vectors.len) return;
    vectors[len.*] = .{ .base = bytes.ptr, .len = bytes.len };
    len.* += 1;
}

fn closeSocket(fd: posix.socket_t) void {
    _ = posix.system.close(fd);
}

/// A host with more addresses than any buffer here holds, as `/etc/hosts` can
/// list them.
fn manyAddresses(
    _: ?*anyopaque,
    _: net.HostName,
    resolved: *std.Io.Queue(net.HostName.LookupResult),
    options: net.HostName.LookupOptions,
) net.HostName.LookupError!void {
    const io = sync.io();
    defer resolved.close(io);
    for (0..1000) |i| {
        const address: net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, @intCast(i / 256), @intCast(i % 256) }, .port = options.port } };
        resolved.putOneUncancelable(io, .{ .address = address }) catch |err| switch (err) {
            error.Closed => unreachable,
        };
    }
}

test "a host may have any number of addresses" {
    if (builtin.os.tag == .windows or builtin.single_threaded) return error.SkipZigTest;
    var addresses: [max_addresses]net.IpAddress = undefined;
    const len = try collect(manyAddresses, null, try .init("many.test"), .{ .port = 4318 }, &addresses);
    try std.testing.expectEqual(max_addresses, len);
    for (addresses, 0..) |address, i| try std.testing.expectEqual(i, address.ip4.bytes[3]);
}

fn connectWithin(addresses: []const net.IpAddress, timeout_ms: u64) !net.Socket {
    const scope = time_limit.start(timeout_ms);
    defer scope.end();
    return connectFirst(addresses);
}

fn openDescriptors() usize {
    var count: usize = 0;
    for (0..1024) |fd| {
        const rc = posix.system.fcntl(@intCast(fd), posix.F.GETFD, @as(usize, 0));
        if (posix.errno(rc) == .SUCCESS) count += 1;
    }
    return count;
}

test "an address that does not answer does not hold up the others" {
    // Linux drops connection attempts to a listener with a full queue.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = sync.io();
    var any: net.IpAddress = .{ .ip4 = .loopback(0) };
    var silent = try any.listen(io, .{ .kernel_backlog = 0 });
    defer silent.deinit(io);
    var working = try any.listen(io, .{});
    defer working.deinit(io);

    var fill: [8]posix.socket_t = undefined;
    for (&fill) |*fd| fd.* = try startConnect(&silent.socket.address);
    defer for (fill) |fd| closeSocket(fd);

    const silent_address = silent.socket.address;
    const open_before = openDescriptors();
    const socket = try connectWithin(&.{ silent_address, working.socket.address }, 60_000);
    defer closeSocket(socket.handle);
    // The attempt that lost is closed.
    try std.testing.expectEqual(open_before + 1, openDescriptors());
    try std.testing.expectEqual(working.socket.address.getPort(), socket.address.getPort());

    try std.testing.expectError(error.Timeout, connectWithin(&.{ silent_address, silent_address }, 400));
    try std.testing.expectEqual(open_before + 1, openDescriptors());
}

test "a refused address is followed by the next one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = sync.io();
    var any: net.IpAddress = .{ .ip4 = .loopback(0) };
    var closed = try any.listen(io, .{});
    const refused = closed.socket.address;
    closed.deinit(io);
    var working = try any.listen(io, .{});
    defer working.deinit(io);

    const socket = try connectWithin(&.{ refused, working.socket.address }, 60_000);
    defer closeSocket(socket.handle);
    try std.testing.expectEqual(working.socket.address.getPort(), socket.address.getPort());
    try std.testing.expectError(error.ConnectionRefused, connectWithin(&.{refused}, 60_000));
}

test "nothing is read or written after the deadline, even if the socket is ready" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = sync.io();
    var any: net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try any.listen(io, .{});
    defer listener.deinit(io);
    const socket = try connectWithin(&.{listener.socket.address}, 60_000);
    defer closeSocket(socket.handle);
    const peer = try listener.accept(io);
    defer peer.close(io);
    var peer_writer = peer.writer(io, &.{});
    try peer_writer.interface.writeAll("data");

    var buf: [2]u8 = undefined;
    var buffers = [_][]u8{&buf};
    // Waits until the data has arrived.
    try std.testing.expect(try read(null, socket.handle, &buffers) > 0);
    const scope = time_limit.start(0);
    defer scope.end();
    try std.testing.expectError(error.Timeout, read(null, socket.handle, &buffers));
    try std.testing.expectError(error.ConnectionResetByPeer, write(null, socket.handle, "x", &.{""}, 1));
}
