// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// Local collectors that misbehave, for tests.

const std = @import("std");
const builtin = @import("builtin");
const sync = @import("../../internal/sync.zig");

/// What a request has to end with, so that the server knows it is complete.
pub const request_body = "end-of-request";

/// Answers one request with fixed bytes, and then does something else than a
/// proper server. Must not move after `start`.
pub const ScriptedServer = struct {
    listener: std.Io.net.Server,
    response: []const u8,
    then: Then,
    stopped: std.Io.Event = .unset,
    thread: std.Thread = undefined,
    url_buf: [64]u8 = undefined,

    pub const Then = enum {
        /// Close the connection.
        close,
        /// Keep it open without sending more.
        hold,
        /// Abort it with a TCP reset. Not on Windows.
        reset,
        /// Send more data for as long as the client reads.
        flood,
        /// Send the response after the first bytes of the request, and close.
        answer_early,
        /// Send the response itself one byte at a time, and never finish.
        drip,
    };

    pub fn init(response: []const u8, then: Then) !ScriptedServer {
        var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        return .{ .listener = try address.listen(sync.io(), .{}), .response = response, .then = then };
    }

    pub fn start(self: *ScriptedServer) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    pub fn deinit(self: *ScriptedServer) void {
        self.stopped.set(sync.io());
        // The client may have run out of time before it connected, and the
        // thread would wait for it for ever.
        if (self.listener.socket.address.connect(sync.io(), .{ .mode = .stream })) |stream| stream.close(sync.io()) else |_| {}
        self.thread.join();
        self.listener.deinit(sync.io());
    }

    pub fn url(self: *ScriptedServer) ![]const u8 {
        return std.fmt.bufPrint(&self.url_buf, "http://127.0.0.1:{d}/", .{self.listener.socket.address.getPort()});
    }

    fn run(self: *ScriptedServer) void {
        // The client may go away at any time.
        self.serve() catch {};
    }

    fn serve(self: *ScriptedServer) !void {
        const io = sync.io();
        const stream = try self.listener.accept(io);
        defer stream.close(io);
        var read_buf: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buf);
        if (self.then == .answer_early) try reader.interface.fillMore();
        while (self.then != .answer_early and !std.mem.endsWith(u8, reader.interface.buffered(), request_body)) try reader.interface.fillMore();

        var writer = stream.writer(io, &.{});
        if (self.then != .drip) try writer.interface.writeAll(self.response);
        switch (self.then) {
            .close, .answer_early => {},
            .hold => self.stopped.waitUncancelable(io),
            .reset => if (builtin.os.tag != .windows) {
                // Closing then discards unsent data and resets.
                const linger: extern struct { on: c_int, seconds: c_int } = .{ .on = 1, .seconds = 0 };
                try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.LINGER, std.mem.asBytes(&linger));
            },
            .flood => while (true) try writer.interface.writeAll("z" ** 4096),
            .drip => while (true) for (self.response) |*byte| {
                if (self.stopped.isSet()) return;
                try writer.interface.writeAll(byte[0..1]);
                try std.Io.sleep(io, .fromMilliseconds(20), .awake);
            },
        }
    }
};
