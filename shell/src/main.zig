//! `aid` — Zig shell entry point.
//!
//! Mirrors rust/crates/aid-cli/src/main.rs: SIGPIPE is left at its default so
//! a closed pipe (`aid --help | head`) ends the process quietly; argv skips
//! the binary name; the exit code comes from the dispatch chain.

const std = @import("std");
const dispatch = @import("cli/dispatch.zig");
const term = @import("term.zig");

comptime {
    if (@import("builtin").os.tag == .windows) {
        _ = @import("win_unwind.zig");
    }
}

pub var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);

/// Process-lifetime allocator. The CLI is short-lived; everything is freed
/// when the arena dies at exit.
pub fn a() std.mem.Allocator {
    return arena_state.allocator();
}

pub fn main() u8 {
    const alloc = a();
    const args = std.process.argsAlloc(alloc) catch return 1;
    defer std.process.argsFree(alloc, args);

    const argv = if (args.len > 1) args[1..] else args[0..0];
    term.init(alloc);
    defer term.flushAll();
    const code = dispatch.run(argv);
    return code;
}

test {
    _ = @import("term.zig");
    _ = @import("cli/args.zig");
    _ = @import("cli/dispatch.zig");
    _ = @import("util.zig");
    _ = @import("err.zig");
    _ = @import("spinner.zig");
    _ = @import("ffi.zig");
    _ = @import("config/config.zig");
    _ = @import("config/profiles.zig");
    _ = @import("config/paths.zig");
    _ = @import("config/project_config.zig");
    _ = @import("config/projects.zig");
    _ = @import("project/detect.zig");
    _ = @import("sdk/mod.zig");
    _ = @import("doctor/mod.zig");
    _ = @import("select.zig");
    _ = @import("cli/commands/discover.zig");
}
