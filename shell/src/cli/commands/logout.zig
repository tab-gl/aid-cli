//! cli/commands/logout.zig — `aid logout`: delete the stored session.
//! Port of rust/crates/aid-cli/src/cli/commands/logout.rs (offline; the Zig
//! shell owns the token-file deletion, matching token::clear semantics).

const std = @import("std");
const main_mod = @import("../../main.zig");
const term = @import("../../term.zig");
const errmod = @import("../../err.zig");
const paths = @import("../../config/paths.zig");
const storage = @import("../../config/storage.zig");
const profiles = @import("../../config/profiles.zig");

const alloc = main_mod.a;

const USAGE = "Usage: aid logout";

pub fn run(args: []const []const u8) error{AidFailure, OutOfMemory}!void {
    if (args.len == 1 and (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h"))) {
        term.println(USAGE);
        return;
    }
    if (args.len != 0) {
        return errmod.failMsg(USAGE);
    }
    try clearTokens();
    term.success("Signed out. Local tokens deleted.");
}

/// Port of token::clear(): hold the exclusive lock file, then unlink the
/// session tokens (missing file counts as success).
pub fn clearTokens() error{AidFailure, OutOfMemory}!void {
    const config_dir = try paths.configDir();
    const active = profiles.activeNameBestEffort(config_dir);
    const tokens_path = profiles.tokensFileFor(config_dir, active);

    try storage.ensurePrivateDir(config_dir);
    try storage.hardenDir(config_dir);

    const lock_path = std.fmt.allocPrint(alloc(), "{s}.lock", .{tokens_path}) catch return error.OutOfMemory;
    const lock_file = std.fs.cwd().createFile(lock_path, .{ .truncate = false, .mode = storage.PRIVATE_FILE_MODE }) catch |e| {
        errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not open the session lock: {s}", .{@errorName(e)}) catch "Could not open the session lock.");
        return error.AidFailure;
    };
    defer lock_file.close();
    // Exclusive lock (flock on POSIX, LockFileEx on Windows); blocking is fine
    // — logout never contends for long.
    lock_file.lock(.exclusive) catch {
        errmod.last_error = errmod.newError("Could not acquire the session lock.");
        return error.AidFailure;
    };

    std.fs.cwd().deleteFile(tokens_path) catch |e| switch (e) {
        error.FileNotFound => {},
        else => {
            errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not delete the stored session: {s}", .{@errorName(e)}) catch "Could not delete the stored session.");
            return error.AidFailure;
        },
    };
}
