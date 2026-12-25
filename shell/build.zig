const std = @import("std");

// Build for the `aid` Zig shell.
//
// Production: static, no libc for shell code (`-fno-...` none needed; pure Zig
// std). When linking the Rust `aid-core` staticlib, add:
//   b.addObjectFile(.{ .cwd_relative = "libaid_core.a" });
//   b.linkLibC(); // musl libc, static, carried by the core archive only
//
// Pinned toolchains (see BUILD.md): Zig 0.14.1, Rust 1.88.0.

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });

    const exe = b.addExecutable(.{
        .name = "aid",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    // The FFI boundary is extern "c"; libc is carried by the core archive in
    // production builds (musl, static). Always declared here so the shell
    // links standalone too.
    exe.linkLibC();
    exe.root_module.strip = true;
    b.installArtifact(exe);

    // Optional: a zig libc configuration file (include_dir/lib_dir lines) for
    // targets where zig cannot provide libc itself - Android needs the NDK
    // sysroot: -Dlibc-file=<generated conf>.
    if (b.option([]const u8, "libc-file", "path to a zig libc configuration file")) |libc_file| {
        exe.setLibCFile(.{ .cwd_relative = libc_file });
    }
    // Android links against the NDK's shared bionic libc (no libc.a).
    if (target.result.abi.isAndroid()) {
        exe.linkage = .dynamic;
    }
    // Rust std on windows-gnu needs the Windows crypto and profile APIs.
    if (target.result.os.tag == .windows) {
        exe.linkSystemLibrary("bcrypt");
        exe.linkSystemLibrary("userenv");
    }

    // Optional: link the Rust core staticlib when present next to the shell.
    if (b.option(bool, "core", "link libaid_core.a from ../rust/target/release")) |want| {
        if (want) {
            const core_path = b.option([]const u8, "core-path",
                "path to libaid_core.a (default ../rust/target/release)") orelse
                "../rust/target/release/libaid_core.a";
            exe.addObjectFile(.{ .cwd_relative = core_path });
            // Rust std's EH/backtrace machinery references the GCC unwinder
            // (_Unwind_*) on ELF targets; Zig does not pull it implicitly.
            if (target.result.os.tag == .linux) {
                exe.linkSystemLibrary("gcc_s");
            }
        }
    }

    const tests = b.addTest(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = .Debug,
    });
    tests.linkLibC();
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run shell tests");
    test_step.dependOn(&run_tests.step);
}
