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

const std = @import("std");
const time_limit = @import("../internal/time_limit.zig");
const internal_sync = @import("../internal/sync.zig");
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

/// Lock `mutex`. False when the time limit of the thread passes first.
pub fn lockInTime(mutex: anytype) bool {
    if (time_limit.current() == .none) {
        mutex.lock();
        return true;
    }
    while (!mutex.tryLock()) {
        if (!time_limit.sleep(std.time.ns_per_ms)) return false;
    }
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
/// thread. For processors and readers without a queue.
pub const SerialExport = struct {
    mutex: internal_sync.Mutex = .{},
    /// Threads that have or wait for a turn, and `closed`.
    users: std.atomic.Value(u32) = .init(0),
    /// The limit of every turn. `close` brings it forward.
    deadline: time_limit.Deadline = .{},
    /// Spans or log records left out because an exporter produced them.
    suppressed: std.atomic.Value(u64) = .init(0),

    const closed: u32 = 1 << 31;

    pub const Turn = struct {
        serial: *SerialExport,
        limit: time_limit.Scope,
        exporter: Inside,

        /// Nothing of the `SerialExport` may be used after this.
        pub fn end(self: Turn) void {
            self.exporter.end();
            self.limit.end();
            self.serial.mutex.unlock();
            self.serial.leave();
        }
    };

    /// Wait for the exporter within the time limit of the thread. After
    /// `close` it fails at once.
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
        if (!lockInTime(&self.mutex)) {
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
    /// because that still uses the data. Must not be called by an exporter.
    /// False if it was closed before.
    pub fn close(self: *SerialExport) bool {
        const before = self.users.fetchOr(closed, .acq_rel);
        self.deadline.shorten(time_limit.earliest(time_limit.current(), time_limit.after(time_limit.shutdown_timeout_ms)));
        while (self.users.load(.acquire) != closed) {
            std.Io.sleep(internal_sync.io(), .fromMilliseconds(1), .awake) catch {};
        }
        return before & closed == 0;
    }

    /// Whether a turn is left that began before `close`.
    pub fn closing(self: *const SerialExport) bool {
        return self.users.load(.acquire) != closed;
    }

    fn enter(self: *SerialExport) bool {
        var users = self.users.load(.monotonic);
        // Not even for a moment after `close`, which waits for all to leave.
        while (users & closed == 0) {
            users = self.users.cmpxchgWeak(users, users + 1, .acquire, .monotonic) orelse return true;
        }
        return false;
    }

    fn leave(self: *SerialExport) void {
        _ = self.users.fetchSub(1, .release);
    }
};
