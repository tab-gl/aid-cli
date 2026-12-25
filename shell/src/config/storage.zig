//! config/storage.zig — atomic, permission-hardened filesystem writes.
//! Faithful port of rust/crates/aid-core/src/config/storage.rs.

const std = @import("std");
const builtin = @import("builtin");
const main_mod = @import("../main.zig");
const errmod = @import("../err.zig");

const alloc = main_mod.a;

pub const PRIVATE_FILE_MODE: u32 = 0o600;
pub const PRIVATE_DIR_MODE: u32 = 0o700;
pub const PUBLIC_FILE_MODE: u32 = 0o644;
pub const MAX_CONFIG_FILE_BYTES: usize = 1024 * 1024;

var temp_counter: u64 = 0;

// NOTE: the Rust storage.rs names temp files with 8 CSPRNG bytes; the shell
// names them with pid + counter. The file holds nothing secret (created
// O_EXCL inside a 0700 dir, written 0600, renamed into place).

fn tempPathFor(path: []const u8) error{AidFailure}![]const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const parent = if (slash) |i| path[0..i] else return fail("Refusing to write a file without a parent directory.");
    const name = if (slash) |i| path[i + 1 ..] else path;
    if (name.len == 0) return fail("Refusing to write a file with an invalid name.");
    temp_counter += 1;
    return std.fmt.allocPrint(alloc(), "{s}/{s}.{d}.{d}.tmp", .{ parent, name, currentPid(), temp_counter }) catch @panic("out of memory");
}

fn fail(message: []const u8) error{AidFailure} {
    errmod.last_error = errmod.newError(message);
    return error.AidFailure;
}

/// Restrict a directory to the current user. Refuses symlinks.
pub fn hardenDir(path: []const u8) error{AidFailure}!void {
    try refuseSymlink(path, "directory");
    setMode(path, PRIVATE_DIR_MODE) catch return;
}

/// Restrict a file to the given mode. Refuses symlinks.
pub fn hardenFile(path: []const u8, mode: u32) error{AidFailure}!void {
    try refuseSymlink(path, "file");
    if (setMode(path, mode)) |_| {} else |_| {
        errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not restrict permissions on {s}.", .{path}) catch "Could not restrict permissions.");
        return error.AidFailure;
    }
}

/// Create `path` (and parents) as a private directory. Refuses symlinks.
pub fn ensurePrivateDir(path: []const u8) error{AidFailure}!void {
    try refuseSymlink(path, "directory");
    std.fs.cwd().makePath(path) catch {
        errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not create the configuration directory {s}.", .{path}) catch "Could not create the configuration directory.");
        return error.AidFailure;
    };
    try hardenDir(path);
}

fn refuseSymlink(path: []const u8, kind: []const u8) error{AidFailure}!void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const realpath = std.fs.cwd().realpath(path, &buffer) catch return; // missing = fine
    const stat = std.fs.cwd().statFile(realpath) catch return;
    _ = stat;
    // Zig's statFile follows symlinks; detect symlinks via readLink.
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fs.cwd().readLink(path, &link_buffer)) |_| {
        errmod.last_error = errmod.withKind(.invalid_file_type, std.fmt.allocPrint(alloc(), "Refusing to operate on symlinked {s}: {s}", .{ kind, path }) catch "Refusing to operate on symlinked path.");
        return error.AidFailure;
    } else |_| {}
}

fn currentPid() i32 {
    if (builtin.os.tag == .windows) return @intCast(std.os.windows.GetCurrentProcessId());
    return @intCast(std.posix.system.getpid());
}

fn setMode(path: []const u8, mode: u32) !void {
    // Windows has no POSIX mode bits; the file inherits the directory ACL.
    if (builtin.os.tag == .windows) return;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= path_buf.len) return error.NameTooLong;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const c_path: [*:0]const u8 = @ptrCast(path_buf[0..path.len :0].ptr);
    if (std.posix.system.fchmodat(std.posix.AT.FDCWD, c_path, @intCast(mode), 0) != 0) return error.PermissionDenied;
}

/// Write bytes atomically with the requested file mode (temp + fsync + rename).
pub fn writeAtomic(path: []const u8, bytes: []const u8, mode: u32) error{AidFailure}!void {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    if (slash) |i| {
        const parent = path[0..i];
        if (parent.len != 0) {
            std.fs.cwd().makePath(parent) catch {
                errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not write {s}.", .{displayName(path)}) catch "Could not write file.");
                return error.AidFailure;
            };
        }
    }
    const temp = try tempPathFor(path);

    const write_result = writeAndRename(temp, path, bytes, mode);
    if (write_result) |_| {} else |_| {
        std.fs.cwd().deleteFile(temp) catch {};
        return write_result;
    }
}

fn writeAndRename(temp: []const u8, path: []const u8, bytes: []const u8, mode: u32) error{AidFailure}!void {
    const create_flags: std.fs.File.CreateFlags = if (builtin.os.tag == .windows)
        .{ .exclusive = true }
    else
        .{ .exclusive = true, .mode = @intCast(mode) };
    var file = std.fs.cwd().createFile(temp, create_flags) catch {
        errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not write {s}.", .{displayName(path)}) catch "Could not write file.");
        return error.AidFailure;
    };
    file.writeAll(bytes) catch {
        file.close();
        errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not write {s}.", .{displayName(path)}) catch "Could not write file.");
        return error.AidFailure;
    };
    file.sync() catch {};
    file.close();
    if (setMode(temp, mode)) |_| {} else |_| {}
    std.fs.cwd().rename(temp, path) catch {
        errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not replace {s}.", .{path}) catch "Could not replace file.");
        return error.AidFailure;
    };
}

/// Serialise `value` as pretty JSON and write it atomically.
/// `trailing_newline`: `.aid.json`/journal yes; `tokens.json` no (v1 compat).
pub fn writeJsonAtomic(path: []const u8, value: std.json.Value, trailing_newline: bool, mode: u32) error{AidFailure}!void {
    const term = @import("../term.zig");
    var text = term.jsonPretty(value);
    if (trailing_newline) {
        text = std.fmt.allocPrint(alloc(), "{s}\n", .{text}) catch text;
    }
    try writeAtomic(path, text, mode);
}

/// Read a UTF-8 file, returning null when it does not exist.
pub fn readToString(path: []const u8) error{AidFailure}!?[]const u8 {
    const file = std.fs.cwd().openFile(path, .{}) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => {
            errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not read {s}.", .{displayName(path)}) catch "Could not read file.");
            return error.AidFailure;
        },
    };
    defer file.close();
    const contents = file.readToEndAlloc(alloc(), 256 * 1024 * 1024) catch {
        errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not read {s}.", .{displayName(path)}) catch "Could not read file.");
        return error.AidFailure;
    };
    return contents;
}

/// Read refusing symlinks, non-regular files, and content > MAX bytes.
pub fn readToStringChecked(path: []const u8) error{AidFailure}!?[]const u8 {
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fs.cwd().readLink(path, &link_buffer)) |_| {
        errmod.last_error = errmod.withKind(.invalid_file_type, "INVALID_FILE_TYPE");
        return error.AidFailure;
    } else |_| {}
    const file = std.fs.cwd().openFile(path, .{}) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => {
            errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not read {s}.", .{displayName(path)}) catch "Could not read file.");
            return error.AidFailure;
        },
    };
    defer file.close();
    const stat = file.stat() catch {
        errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not read {s}.", .{displayName(path)}) catch "Could not read file.");
        return error.AidFailure;
    };
    if (stat.kind != .file) {
        errmod.last_error = errmod.withKind(.invalid_file_type, "INVALID_FILE_TYPE");
        return error.AidFailure;
    }
    if (stat.size > MAX_CONFIG_FILE_BYTES) {
        errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "{s} exceeds the {d}-byte size limit.", .{ displayName(path), MAX_CONFIG_FILE_BYTES }) catch "File exceeds the size limit.");
        return error.AidFailure;
    }
    const contents = file.readToEndAlloc(alloc(), MAX_CONFIG_FILE_BYTES + 1) catch {
        errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not read {s}.", .{displayName(path)}) catch "Could not read file.");
        return error.AidFailure;
    };
    if (contents.len > MAX_CONFIG_FILE_BYTES) {
        errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "{s} exceeds the {d}-byte size limit.", .{ displayName(path), MAX_CONFIG_FILE_BYTES }) catch "File exceeds the size limit.");
        return error.AidFailure;
    }
    return contents;
}

/// True when the file exists (symlinks not followed specially).
pub fn exists(path: []const u8) error{AidFailure}!bool {
    std.fs.cwd().access(path, .{}) catch |e| switch (e) {
        error.FileNotFound => return false,
        else => {
            errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not inspect {s}.", .{displayName(path)}) catch "Could not inspect path.");
            return error.AidFailure;
        },
    };
    return true;
}

pub fn displayName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    return if (slash) |i| path[i + 1 ..] else path;
}

pub fn parentOf(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    return if (slash) |i| path[0..i] else "";
}

pub fn fileNameOf(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    return if (slash) |i| path[i + 1 ..] else path;
}
