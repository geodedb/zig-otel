// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 DevNW
//
// ThreadSanitizer for the test programs, used by build.zig (ENG-8173).

const std = @import("std");

/// Why ThreadSanitizer cannot work for `target`, or null if it can. Zig 0.16
/// would fail with compiler errors in the runtime library, or build a program
/// that crashes.
pub fn problemWith(host: std.Target, target: std.Target) ?[]const u8 {
    switch (target.cpu.arch) {
        .x86_64, .aarch64, .loongarch64, .mips64, .mips64el, .powerpc64, .powerpc64le, .riscv64, .s390x => {},
        else => return "it does not support this processor",
    }
    switch (target.os.tag) {
        .linux, .freebsd, .netbsd => {},
        .macos => if (host.os.tag != .macos) return "for macOS it needs Apple's SDK, so build on a Mac",
        else => return "it does not support this system",
    }
    if (target.abi.isMusl()) return "programs linked with musl crash at startup, use the gnu ABI";
    return null;
}

/// The only place that turns ThreadSanitizer on: for each test program that
/// `step` runs or compiles. Imported modules inherit the setting.
pub fn enable(step: *std.Build.Step) void {
    for (step.dependencies.items) |dependency| {
        const program = if (dependency.cast(std.Build.Step.Run)) |run|
            run.producer orelse continue
        else
            dependency.cast(std.Build.Step.Compile) orelse continue;
        program.root_module.sanitize_thread = true;
        // Zig's own backend, the default for Debug on x86_64, accepts the
        // flag but instruments nothing.
        program.use_llvm = true;
    }
}

/// ENG-8173: a program with a deliberate race, which fails the test run when
/// the sanitizer does not report it.
pub fn addGuard(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step {
    // The race is in an imported module, as the code under test is.
    const racy_counter = b.createModule(.{
        .root_source_file = b.path("test/tsan_racy_counter.zig"),
        .target = target,
        .optimize = optimize,
    });
    const guard = b.addExecutable(.{
        .name = "tsan-guard",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/tsan_guard.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "racy_counter", .module = racy_counter }},
        }),
    });
    const run = b.addRunArtifact(guard);
    run.setName("run tsan-guard (must report its deliberate race)");
    // Whoever runs the build may have set other options.
    run.setEnvironmentVariable("TSAN_OPTIONS", "");
    run.expectStdErrMatch("WARNING: ThreadSanitizer: data race");
    run.expectExitCode(66);
    return &run.step;
}
