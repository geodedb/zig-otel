// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// Loopback gRPC server harness for the OTLP/gRPC exporter integration
// test. Lives inside the library's source tree (rather than under
// `test/`) for one structural reason: Zig 0.16 forbids the same source
// file belonging to two distinct modules, and the `grpc-zig` package
// exposes its `grpc-client` and `grpc-server` modules with overlapping
// transitive imports (`proto/service.zig`, `transport.zig`, etc.).
// Pulling both into the same compilation through two separate modules
// trips the collision regardless of which consumer adds them. The
// otel `build.zig` works around this by synthesizing a single
// "umbrella" module (`grpc_zig`) rooted at
// `third_party/grpc_zig/all.zig` that imports both client and server
// as siblings inside one module identity. By hosting this harness
// inside the otel source tree it can use the same umbrella import
// (`@import("grpc_zig")`) the exporter uses, so the loopback test
// reaches the server via `otel.exporters.otlp_grpc_test_server.*`
// without adding a second grpc-zig consumer module.
//
// Cleartext h2 (h2c) is used — no TLS in the loopback path. This mirrors
// the Phase 6 `tls_loopback` decision: TLS is upstream-tested, our gRPC
// transport speaks the same wire shape over either a plain or
// TLS-wrapped socket, and standing up self-signed certs would only test
// `std.crypto.tls` and the grpc-zig TLS shim, neither of which we own.
//
// The caller has to call `shutdown()` on the `Server`, after the client has
// closed its connections. `endpoint()` is for `OtlpConfig.endpoint`.

const std = @import("std");
const build_options = @import("build_options");
const sync = @import("../internal/sync.zig");

pub const Server = if (build_options.use_devnw_grpc) RealServer else Stub;

/// Spin up an in-process loopback gRPC server bound to `127.0.0.1:0` on
/// a background thread. The returned `Server` is heap-allocated and the
/// caller must free it via `shutdown()`. When the
/// `-Dotel_use_devnw_grpc` flag is off this returns
/// `error.SkipZigTest` so the calling test self-skips.
pub fn startLoopbackGrpc(allocator: std.mem.Allocator) !*Server {
    if (!build_options.use_devnw_grpc) return error.SkipZigTest;
    return RealServer.start(allocator);
}

// ---------------------------------------------------------------------------
// Real implementation — only resolves when the build flag is on.
// ---------------------------------------------------------------------------

const grpc_zig = if (build_options.use_devnw_grpc) @import("grpc_zig") else struct {};

const RealServer = struct {
    allocator: std.mem.Allocator,
    threaded: std.Io.Threaded,
    /// That of `threaded`, except for `accept`.
    vtable: std.Io.VTable,
    server: grpc_zig.GrpcServer,
    /// Connections that `server` admits at a time.
    max_connections: usize,
    thread: std.Thread,
    stopping: std.atomic.Value(bool) = .init(false),
    mutex: sync.Mutex = .{},
    request_count: usize = 0,
    last_request: std.ArrayList(u8) = .empty,

    pub fn endpoint(self: *RealServer, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}", .{self.server.server.socket.address.getPort()});
    }

    pub fn requestCount(self: *RealServer) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.request_count;
    }

    /// The message of the latest request; the caller frees it.
    pub fn lastRequest(self: *RealServer, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return allocator.dupe(u8, self.last_request.items);
    }

    /// Ends all threads of the server before it closes the socket and frees
    /// what they use. Waits for clients that are still connected.
    pub fn shutdown(self: *RealServer) void {
        const io = self.ioWithStop();
        self.stopping.store(true, .release);
        // The accept loop has no other way to stop, and closing a socket does
        // not wake a thread that waits in `accept` on Linux.
        if (self.server.server.socket.address.connect(io, .{ .mode = .stream })) |stream| {
            stream.close(io);
        } else |err| std.debug.panic("cannot wake the accept loop: {t}", .{err});
        self.thread.join();
        // The threads of connections are detached; each holds a permit.
        for (0..self.max_connections) |_| self.server.conn_sem.waitUncancelable(io);

        const allocator = self.allocator;
        active_server = null;
        self.last_request.deinit(allocator);
        self.server.deinit();
        self.threaded.deinit();
        allocator.destroy(self);
    }

    fn ioWithStop(self: *RealServer) std.Io {
        return .{ .userdata = &self.threaded, .vtable = &self.vtable };
    }

    fn start(allocator: std.mem.Allocator) !*RealServer {
        const self = try allocator.create(RealServer);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .threaded = .init(allocator, .{}),
            .vtable = undefined,
            .server = undefined,
            .max_connections = undefined,
            .thread = undefined,
        };
        errdefer self.threaded.deinit();
        self.vtable = self.threaded.io().vtable.*;
        self.vtable.netAccept = acceptUntilStopped;

        // The key only matters with `require_auth`, which stays off.
        self.server = try .initWithBind(allocator, self.ioWithStop(), "127.0.0.1", 0, "");
        errdefer self.server.deinit();
        self.max_connections = self.server.conn_sem.permits;
        for (export_methods) |method| {
            try self.server.handlers.append(allocator, .{ .name = method, .handler_fn = exportHandler });
        }

        active_server = self;
        errdefer active_server = null;
        self.thread = try std.Thread.spawn(.{}, runDaemon, .{self});
        return self;
    }
};

const export_methods = [_][]const u8{
    "/opentelemetry.proto.collector.trace.v1.TraceService/Export",
    "/opentelemetry.proto.collector.metrics.v1.MetricsService/Export",
    "/opentelemetry.proto.collector.logs.v1.LogsService/Export",
};

/// The upstream `Handler` signature has no context, so the handler finds its
/// server here. Loopback tests run one server at a time.
var active_server: ?*RealServer = null;

/// `Io.VTable.netAccept` that fails once the server is to stop, which ends the
/// loop in `GrpcServer.start`.
fn acceptUntilStopped(
    userdata: ?*anyopaque,
    listener: std.Io.net.Socket.Handle,
    options: std.Io.net.Server.AcceptOptions,
) std.Io.net.Server.AcceptError!std.Io.net.Socket {
    const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
    const self: *RealServer = @alignCast(@fieldParentPtr("threaded", threaded));
    const io = threaded.io();
    const socket = try io.vtable.netAccept(userdata, listener, options);
    if (!self.stopping.load(.acquire)) return socket;
    socket.close(io);
    return error.SocketNotListening;
}

fn runDaemon(self: *RealServer) void {
    self.server.start() catch |err| {
        if (!self.stopping.load(.acquire)) std.debug.panic("the loopback gRPC server stopped: {t}", .{err});
    };
}

const TransportType = if (build_options.use_devnw_grpc) grpc_zig.Transport else void;

fn exportHandler(
    request: []const u8,
    _: []const u8,
    trans: *TransportType,
    _: std.mem.Allocator,
) anyerror!void {
    const self = active_server.?;
    {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.request_count += 1;
        self.last_request.clearRetainingCapacity();
        try self.last_request.appendSlice(self.allocator, request);
    }
    // The reply of all three services is empty when nothing was rejected. The
    // client closes the connection as soon as it has the message, which may be
    // before the trailers are sent. If it misses the message, its export fails.
    trans.writeMessage("") catch {};
}

// ---------------------------------------------------------------------------
// Stub — keeps the file compilable when the grpc flag is off so the
// otel module's `pub const otlp_grpc_test_server = @import(...)` works
// regardless of build configuration.
// ---------------------------------------------------------------------------

const Stub = struct {
    pub fn endpoint(_: *Stub, _: []u8) ![]const u8 {
        return error.SkipZigTest;
    }

    pub fn requestCount(_: *Stub) usize {
        return 0;
    }

    pub fn lastRequest(_: *Stub, _: std.mem.Allocator) ![]u8 {
        return error.SkipZigTest;
    }

    pub fn shutdown(_: *Stub) void {}
};
