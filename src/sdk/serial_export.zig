// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// Calls an exporter on one thread at a time (ENG-8277).
//
// The specification has the processors and readers of the SDK synchronize the
// calls of Export "to make sure that they are not invoked concurrently".
// Exporters therefore need no lock of their own. That holds for one processor
// or reader; an instance shared by two of them is called by both, and has to
// synchronize itself.
//
// Exporters may use instrumented code. What a thread produces while it is in
// an exporter must not be exported on the spot: the same exporter would call
// itself without end or wait for itself, and two exporters could wait for
// each other. `insideExporter` tells the processors about it, whichever
// signal the exporter is for.
//
// It does not know about other threads. An exporter must not wait for a
// thread that ends a span, logs a record or calls `forceFlush` or `shutdown`:
// that thread waits for the exporter in turn. The first three give up after
// `TurnLock.wait_ms`; `shutdown` waits until the exporter returns.

const std = @import("std");
const time_limit = @import("../internal/time_limit.zig");
const internal_sync = @import("../internal/sync.zig");
const TurnLock = @import("../internal/turn_lock.zig").TurnLock;
const SpanExportResult = @import("export.zig").SpanExportResult;

const log = std.log.scoped(.otel);

threadlocal var inside: bool = false;

/// Whether an exporter of the SDK is running on this thread.
pub fn insideExporter() bool {
    return inside;
}

/// Marks this thread as being in an exporter until `end`.
pub const Inside = struct {
    before: bool,

    pub fn begin() Inside {
        defer inside = true;
        return .{ .before = inside };
    }

    pub fn end(self: Inside) void {
        inside = self.before;
    }
};

/// Whether the exporter that is called under `turns` is itself calling the
/// shutdown of its processor. That has to do nothing then, or it would wait
/// for its own caller.
pub fn calledByOwnExporter(turns: *TurnLock, comptime items: []const u8) bool {
    if (!turns.isMine()) return false;
    log.warn("an exporter of " ++ items ++ " called shutdown during an export: ignored", .{});
    return true;
}

/// Spans or log records that a processor without a queue could not export.
/// Whoever ended the span or logged the record is not told, and there is no
/// log line for each, because a log bridge would turn it into another record.
pub const ExportFailures = struct {
    /// Guards the other fields.
    mutex: internal_sync.Mutex = .{},
    count: u64 = 0,
    latest: anyerror = error.ExportFailed,
    /// `count` as of the last `forceFlush`.
    returned: u64 = 0,
    warned: bool = false,

    /// Take the result of exporting one item.
    pub fn check(self: *ExportFailures, result: anyerror!SpanExportResult) void {
        const err: anyerror = if (result) |value| switch (value) {
            .success, .partial_success => return,
            .failure => error.ExportFailed,
        } else |err| err;
        self.mutex.lock();
        defer self.mutex.unlock();
        self.count += 1;
        self.latest = err;
    }

    /// Return the latest error, unless an earlier call did.
    pub fn flush(self: *ExportFailures) anyerror!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.count == self.returned) return;
        self.returned = self.count;
        return self.latest;
    }

    /// Log the number of lost items, only once.
    pub fn warn(self: *ExportFailures, comptime items: []const u8) void {
        self.mutex.lock();
        const count = if (self.warned) 0 else self.count;
        self.warned = self.warned or count > 0;
        const latest = self.latest;
        self.mutex.unlock();
        if (count > 0) log.warn(items ++ " not exported: {d}, the last because of {t}", .{ count, latest });
    }
};

/// The turns of the threads that want to use an exporter, each on its own
/// thread. For processors without a queue.
pub const SerialExport = struct {
    /// Its `users` are the threads that have or wait for a turn.
    turns: TurnLock = .{},
    /// Allow no more turns. Guarded by `turns.open`.
    closed: bool = false,
    /// The limit of every turn. `close` brings it forward.
    deadline: time_limit.Deadline = .{},
    /// Spans or log records left out because an exporter produced them.
    suppressed: std.atomic.Value(usize) = .init(0),

    pub const Turn = struct {
        serial: *SerialExport,
        limit: time_limit.Scope,
        exporter: Inside,

        /// Nothing of the `SerialExport` may be used after this.
        pub fn end(self: Turn) void {
            self.exporter.end();
            self.limit.end();
            const turns = &self.serial.turns;
            turns.open();
            defer turns.close();
            turns.unlockOpened();
            turns.users -|= 1;
        }
    };

    /// Wait for the exporter within the time limit of the thread, or
    /// `TurnLock.wait_ms`. After `close` it fails at once.
    pub fn begin(self: *SerialExport) error{ CalledByExporter, ExportTimeout, ShutDown }!Turn {
        if (inside) return error.CalledByExporter;
        if (!self.enter()) return error.ShutDown;
        errdefer self.leave();
        return self.waitForTurn();
    }

    /// `begin` for the export of one item. Null if it cannot be exported,
    /// which is counted in `failures`, or in `suppressed`.
    pub fn beginExport(self: *SerialExport, failures: *ExportFailures) ?Turn {
        if (inside) {
            _ = self.suppressed.fetchAdd(1, .monotonic);
            return null;
        }
        if (!self.enter()) {
            failures.check(error.ShutDown);
            return null;
        }
        if (self.waitForTurn()) |turn| {
            if (!time_limit.hasPassed(time_limit.current())) return turn;
            failures.check(error.ExportTimeout);
            turn.end();
        } else |err| {
            // Before leaving, which `close` waits for.
            failures.check(err);
            self.leave();
        }
        return null;
    }

    /// After `enter`. When it fails, `leave` has to follow.
    fn waitForTurn(self: *SerialExport) error{ExportTimeout}!Turn {
        const limit = time_limit.follow(&self.deadline);
        if (!self.turns.lockInTime()) {
            limit.end();
            return error.ExportTimeout;
        }
        return .{ .serial = self, .limit = limit, .exporter = .begin() };
    }

    /// `forceFlush` of the processor: wait for the exports that are running,
    /// and return the error of one that failed.
    pub fn flush(self: *SerialExport, failures: *ExportFailures, exporter: anytype, timeout_ms: u64) anyerror!void {
        const scope = time_limit.start(timeout_ms);
        defer scope.end();
        const turn = self.begin() catch |err| switch (err) {
            error.ShutDown => return if (self.closing()) error.ShutdownInProgress else failures.flush(),
            else => return err,
        };
        defer turn.end();
        const flushed = exporter.forceFlush(time_limit.remainingMs(time_limit.current()));
        try failures.flush();
        return flushed;
    }

    /// Allow no more turns, bring forward the end of the running one, and wait
    /// for those that began. Longer than the limit if an exporter ignores it,
    /// because that still uses the data. Then warn of the `items` that were
    /// not exported.
    ///
    /// False if it was closed before, or if the exporter calls this itself
    /// during an export. The latter does nothing, because it would wait for
    /// its own caller.
    pub fn close(self: *SerialExport, failures: *ExportFailures, comptime items: []const u8) bool {
        if (calledByOwnExporter(&self.turns, items)) return false;
        const first = self.forbidTurns();
        self.deadline.shorten(time_limit.earliest(time_limit.current(), time_limit.after(time_limit.shutdown_timeout_ms)));
        while (self.closing()) {
            std.Io.sleep(internal_sync.io(), .fromMilliseconds(1), .awake) catch {};
        }
        if (!first) return false;
        failures.warn(items);
        const suppressed = self.suppressed.load(.monotonic);
        if (suppressed > 0) log.warn(items ++ " not exported because an exporter produced them: {d}", .{suppressed});
        return true;
    }

    /// Whether threads are left that have or wait for a turn.
    pub fn closing(self: *SerialExport) bool {
        self.turns.open();
        defer self.turns.close();
        return self.turns.users > 0;
    }

    fn forbidTurns(self: *SerialExport) bool {
        self.turns.open();
        defer self.turns.close();
        defer self.closed = true;
        return !self.closed;
    }

    fn enter(self: *SerialExport) bool {
        self.turns.open();
        defer self.turns.close();
        // Not even for a moment after `close`, which waits for all to leave.
        if (self.closed) return false;
        self.turns.users += 1;
        return true;
    }

    fn leave(self: *SerialExport) void {
        self.turns.open();
        defer self.turns.close();
        self.turns.users -|= 1;
    }
};
