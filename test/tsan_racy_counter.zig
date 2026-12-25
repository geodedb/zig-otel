// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// The deliberate race of `tsan_guard.zig`.

pub var count: u32 = 0;

pub noinline fn increment() void {
    count += 1;
}
