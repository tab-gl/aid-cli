//! doctor/repair.zig — explicitly registered, safe, reversible local repairs
//! for `aid doctor --fix`. Port of doctor/repair.rs.
//!
//! Safety guarantees (Rust parity):
//! * Every repair refuses symlinks.
//! * No repair deletes `tokens.json`, `tokens.json.lock`, or `.aid.json`.
//! * No repair resets authentication, modifies remote state, or touches the
//!   network.

const std = @import("std");
const builtin = @import("builtin");
const main_mod = @import("../main.zig");
const doctor = @import("mod.zig");
const context_mod = @import("context.zig");
const storage = @import("../config/storage.zig");
const project_config = @import("../config/project_config.zig");
const auth_token = @import("../auth_token.zig");

const alloc = main_mod.a;
const DoctorContext = context_mod.DoctorContext;

pub const FIX_TOKEN_PERMISSIONS = "auth.fix_token_permissions";
pub const FIX_LOCK_PERMISSIONS = "auth.fix_lock_permissions";
pub const FIX_CONFIG_DIR_PERMISSIONS = "filesystem.fix_config_dir_permissions";
pub const FIX_PROJECT_CONFIG_PERMISSIONS = "filesystem.fix_project_config_permissions";
pub const CLEAN_STALE_TEMP_FILES = "filesystem.clean_stale_temp_files";
pub const CLEAR_CORRUPT_UPDATE_CACHE = "updates.clear_corrupt_cache";

const PlanOutcome = struct {
    target: []const u8,
    action: []const u8,
    summary: []const u8,
};

/// Describe what applying `repair_id` would change without modifying any files.
pub fn plan(ctx: *const DoctorContext, repair_id: []const u8, check_id: []const u8) doctor.PlannedRepair {
    const outcome = planOutcome(ctx, repair_id);
    return doctor.PlannedRepair{
        .repair_id = repair_id,
        .check_id = check_id,
        .target = outcome.target,
        .action = outcome.action,
        .summary = outcome.summary,
    };
}

fn planOutcome(ctx: *const DoctorContext, repair_id: []const u8) PlanOutcome {
    if (std.mem.eql(u8, repair_id, FIX_TOKEN_PERMISSIONS)) {
        if (ctx.tokensFile()) |path| {
            return .{
                .target = path,
                .action = "chmod 0600",
                .summary = std.fmt.allocPrint(alloc(), "Restrict token file permissions on {s} to 0600.", .{path}) catch "Restrict token file permissions to 0600.",
            };
        }
        return .{ .target = "(unavailable)", .action = "chmod 0600", .summary = "Restrict token file permissions (config dir unavailable)." };
    }
    if (std.mem.eql(u8, repair_id, FIX_LOCK_PERMISSIONS)) {
        if (ctx.tokensFile()) |path| {
            const lock = auth_token.lockPathFor(path);
            return .{
                .target = lock,
                .action = "chmod 0600",
                .summary = std.fmt.allocPrint(alloc(), "Restrict session lock permissions on {s} to 0600.", .{lock}) catch "Restrict session lock permissions to 0600.",
            };
        }
        return .{ .target = "(unavailable)", .action = "chmod 0600", .summary = "Restrict session lock permissions (config dir unavailable)." };
    }
    if (std.mem.eql(u8, repair_id, FIX_CONFIG_DIR_PERMISSIONS)) {
        if (ctx.config_dir) |dir| {
            return .{
                .target = dir,
                .action = "chmod 0700",
                .summary = std.fmt.allocPrint(alloc(), "Restrict configuration directory permissions on {s} to 0700.", .{dir}) catch "Restrict configuration directory permissions to 0700.",
            };
        }
        return .{
            .target = "(unavailable)",
            .action = "chmod 0700",
            .summary = std.fmt.allocPrint(alloc(), "Restrict configuration directory permissions ({s}).", .{ctx.config_dir_err orelse "unavailable"}) catch "Restrict configuration directory permissions.",
        };
    }
    if (std.mem.eql(u8, repair_id, FIX_PROJECT_CONFIG_PERMISSIONS)) {
        const path = std.fmt.allocPrint(alloc(), "{s}/{s}", .{ ctx.cwd, project_config.CONFIG_FILE }) catch project_config.CONFIG_FILE;
        return .{
            .target = path,
            .action = "chmod 0600",
            .summary = std.fmt.allocPrint(alloc(), "Restrict {s} permissions on {s} to 0600.", .{ project_config.CONFIG_FILE, path }) catch "Restrict .aid.json permissions to 0600.",
        };
    }
    if (std.mem.eql(u8, repair_id, CLEAN_STALE_TEMP_FILES)) {
        if (ctx.config_dir) |dir| {
            const names = listTempFiles(dir);
            const detail = if (names.len == 0)
                "No regular *.tmp files to remove."
            else
                std.fmt.allocPrint(alloc(), "Delete {d} leftover *.tmp file(s): {s}", .{ names.len, std.mem.join(alloc(), ", ", names) catch "" }) catch "Delete leftover *.tmp files.";
            return .{ .target = dir, .action = "delete", .summary = detail };
        }
        return .{
            .target = "(unavailable)",
            .action = "delete",
            .summary = std.fmt.allocPrint(alloc(), "Delete leftover *.tmp files ({s}).", .{ctx.config_dir_err orelse "unavailable"}) catch "Delete leftover *.tmp files.",
        };
    }
    if (std.mem.eql(u8, repair_id, CLEAR_CORRUPT_UPDATE_CACHE)) {
        if (ctx.updateCacheFile()) |path| {
            return .{
                .target = path,
                .action = "delete",
                .summary = std.fmt.allocPrint(alloc(), "Delete corrupt update cache file {s}.", .{path}) catch "Delete corrupt update cache file.",
            };
        }
        return .{ .target = "(unavailable)", .action = "delete", .summary = "Delete corrupt update cache file (config dir unavailable)." };
    }
    return .{
        .target = "(none)",
        .action = "none",
        .summary = std.fmt.allocPrint(alloc(), "No safe repair registered for `{s}`.", .{repair_id}) catch "No safe repair registered.",
    };
}

fn listTempFiles(dir: []const u8) [][]const u8 {
    const info = auth_token.statNoFollow(dir) orelse return &.{};
    if (info.is_symlink or !info.is_dir) return &.{};
    var dir_handle = std.fs.cwd().openDir(dir, .{ .iterate = true }) catch return &.{};
    defer dir_handle.close();
    var names = std.ArrayList([]const u8).init(alloc());
    var it = dir_handle.iterate();
    while (it.next() catch null) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".tmp")) continue;
        const full = std.fmt.allocPrint(alloc(), "{s}/{s}", .{ dir, entry.name }) catch continue;
        const fi = auth_token.statNoFollow(full) orelse continue;
        if (fi.is_symlink or !fi.is_file) continue;
        names.append(entry.name) catch {};
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return names.items;
}

pub fn apply(ctx: *const DoctorContext, repair_id: []const u8, check_id: []const u8) doctor.RepairResult {
    const outcome = applyInner(ctx, repair_id);
    return doctor.RepairResult{
        .repair_id = repair_id,
        .check_id = check_id,
        .applied = outcome.applied,
        .message = outcome.message,
    };
}

const ApplyOutcome = struct {
    applied: bool,
    message: []const u8,
};

fn okResult(message: []const u8) ApplyOutcome {
    return .{ .applied = true, .message = message };
}

fn errResult(message: []const u8) ApplyOutcome {
    return .{ .applied = false, .message = message };
}

fn applyInner(ctx: *const DoctorContext, repair_id: []const u8) ApplyOutcome {
    if (std.mem.eql(u8, repair_id, FIX_TOKEN_PERMISSIONS)) {
        if (ctx.tokensFile()) |path| {
            return restrictFile(path, storage.PRIVATE_FILE_MODE, "token file");
        }
        return errResult("Configuration directory is unavailable.");
    }
    if (std.mem.eql(u8, repair_id, FIX_LOCK_PERMISSIONS)) {
        if (ctx.tokensFile()) |path| {
            return restrictFile(auth_token.lockPathFor(path), storage.PRIVATE_FILE_MODE, "session lock file");
        }
        return errResult("Configuration directory is unavailable.");
    }
    if (std.mem.eql(u8, repair_id, FIX_CONFIG_DIR_PERMISSIONS)) {
        if (ctx.config_dir) |dir| {
            return restrictDir(dir, storage.PRIVATE_DIR_MODE);
        }
        return errResult(ctx.config_dir_err orelse "Configuration directory is unavailable.");
    }
    if (std.mem.eql(u8, repair_id, FIX_PROJECT_CONFIG_PERMISSIONS)) {
        const path = std.fmt.allocPrint(alloc(), "{s}/{s}", .{ ctx.cwd, project_config.CONFIG_FILE }) catch project_config.CONFIG_FILE;
        return restrictFile(path, storage.PRIVATE_FILE_MODE, project_config.CONFIG_FILE);
    }
    if (std.mem.eql(u8, repair_id, CLEAN_STALE_TEMP_FILES)) {
        if (ctx.config_dir) |dir| {
            return cleanTempFiles(dir);
        }
        return errResult(ctx.config_dir_err orelse "Configuration directory is unavailable.");
    }
    if (std.mem.eql(u8, repair_id, CLEAR_CORRUPT_UPDATE_CACHE)) {
        if (ctx.updateCacheFile()) |path| {
            return clearCorruptCache(path);
        }
        return errResult("Configuration directory is unavailable.");
    }
    return errResult(std.fmt.allocPrint(alloc(), "No safe repair registered for `{s}`.", .{repair_id}) catch "No safe repair registered.");
}

fn restrictFile(path: []const u8, mode: u32, label: []const u8) ApplyOutcome {
    const info = auth_token.statNoFollow(path) orelse {
        return errResult(std.fmt.allocPrint(alloc(), "Could not inspect {s}.", .{label}) catch "Could not inspect file.");
    };
    if (info.is_symlink or !info.is_file) {
        return errResult(std.fmt.allocPrint(alloc(), "Refusing to change permissions on non-regular {s}.", .{label}) catch "Refusing to change permissions on non-regular file.");
    }
    if (builtin.os.tag == .windows) {
        return errResult(std.fmt.allocPrint(alloc(), "POSIX file mode repair for {s} is not applicable on this platform.", .{label}) catch "POSIX file mode repair is not applicable on this platform.");
    }
    const pathz = alloc().dupeZ(u8, path) catch return errResult("out of memory");
    if (std.posix.system.fchmodat(std.posix.AT.FDCWD, pathz, @intCast(mode), 0) != 0) {
        return errResult(std.fmt.allocPrint(alloc(), "Could not restrict {s} permissions.", .{label}) catch "Could not restrict permissions.");
    }
    return okResult(std.fmt.allocPrint(alloc(), "Restricted {s} permissions to {o:0>4}.", .{ label, mode }) catch "Restricted permissions.");
}

fn restrictDir(dir: []const u8, mode: u32) ApplyOutcome {
    const info = auth_token.statNoFollow(dir) orelse {
        return errResult("Could not inspect configuration directory.");
    };
    if (info.is_symlink or !info.is_dir) {
        return errResult("Refusing to change permissions on a non-directory configuration path.");
    }
    if (builtin.os.tag == .windows) {
        return errResult("POSIX file mode repair for the configuration directory is not applicable on this platform.");
    }
    const pathz = alloc().dupeZ(u8, dir) catch return errResult("out of memory");
    if (std.posix.system.fchmodat(std.posix.AT.FDCWD, pathz, @intCast(mode), 0) != 0) {
        return errResult("Could not restrict configuration directory permissions.");
    }
    return okResult(std.fmt.allocPrint(alloc(), "Restricted configuration directory permissions to {o:0>4}.", .{mode}) catch "Restricted configuration directory permissions.");
}

/// Remove regular, non-symlink `*.tmp` files in `dir`. Returns removed names.
pub fn removeTempFiles(dir: []const u8) ![][]const u8 {
    const info = auth_token.statNoFollow(dir) orelse return &.{};
    if (info.is_symlink or !info.is_dir) {
        return error.RefusingSymlinkedConfigDir;
    }
    var dir_handle = std.fs.cwd().openDir(dir, .{ .iterate = true }) catch {
        return error.CouldNotListConfigDir;
    };
    defer dir_handle.close();
    var removed = std.ArrayList([]const u8).init(alloc());
    var it = dir_handle.iterate();
    while (it.next() catch null) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".tmp")) continue;
        const full = std.fmt.allocPrint(alloc(), "{s}/{s}", .{ dir, entry.name }) catch continue;
        const fi = auth_token.statNoFollow(full) orelse continue;
        if (fi.is_symlink or !fi.is_file) continue;
        if (std.fs.cwd().deleteFile(full)) |_| {
            removed.append(entry.name) catch {};
        } else |_| {}
    }
    std.mem.sort([]const u8, removed.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return removed.items;
}

fn cleanTempFiles(dir: []const u8) ApplyOutcome {
    const removed = removeTempFiles(dir) catch |e| {
        if (e == error.RefusingSymlinkedConfigDir) {
            return errResult("Refusing to scan a symlinked configuration directory.");
        }
        return errResult("Could not list configuration directory.");
    };
    if (removed.len == 0) {
        return okResult("No leftover temporary files needed removal.");
    }
    return okResult(std.fmt.allocPrint(alloc(), "Removed {d} leftover temporary file(s) from the configuration directory.", .{removed.len}) catch "Removed leftover temporary files.");
}

fn clearCorruptCache(path: []const u8) ApplyOutcome {
    const info = auth_token.statNoFollow(path) orelse {
        return errResult("Could not inspect update cache.");
    };
    if (info.is_symlink or !info.is_file) {
        return errResult("Refusing to remove a non-regular update cache path.");
    }
    // Only delete if it is genuinely unreadable or invalid JSON.
    const is_valid = blk: {
        const raw = storage.readToString(path) catch break :blk false;
        const value = std.json.parseFromSliceLeaky(std.json.Value, alloc(), raw orelse break :blk false, .{}) catch break :blk false;
        if (value != .object) break :blk false;
        const checked = value.object.get("checked_at_ms") orelse break :blk false;
        break :blk checked == .integer;
    };
    if (is_valid) {
        return errResult("Update cache is valid; leaving it untouched.");
    }
    std.fs.cwd().deleteFile(path) catch {
        return errResult("Could not remove update cache.");
    };
    return okResult("Removed corrupt update cache (it will regenerate automatically).");
}
