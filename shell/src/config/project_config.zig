//! config/project_config.zig — `.aid.json` and the setup recovery journal.
//! Faithful port of rust/crates/aid-core/src/config/project_config.rs.

const std = @import("std");
const main_mod = @import("../main.zig");
const errmod = @import("../err.zig");
const storage = @import("storage.zig");

const alloc = main_mod.a;

/// Project configuration written by `setup` and `link`.
pub const CONFIG_FILE = ".aid.json";
/// Journal used to recover an interrupted `setup`.
pub const RECOVERY_FILE = ".aid-setup-recovery.json";

pub const Doc = std.json.ObjectMap;

/// Read a project JSON document, returning null when the file is absent.
pub fn read(path: []const u8, name: []const u8) error{AidFailure}!?Doc {
    const raw = storage.readToStringChecked(path) catch |e| {
        if (errmod.last_error) |le| {
            if (le.kind == .invalid_file_type) {
                errmod.last_error = errmod.withKind(.invalid_file_type, std.fmt.allocPrint(alloc(), "{s} must be a regular file, not a symlink. The file was left untouched.", .{name}) catch "Symlinked config file.");
            }
        }
        return e;
    };
    if (raw == null) return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, alloc(), raw.?, .{}) catch {
        errmod.last_error = errmod.withKind(.invalid_json, std.fmt.allocPrint(alloc(), "{s} contains invalid JSON. Fix it before continuing; the file was left untouched.", .{name}) catch "Invalid JSON config file.");
        return error.AidFailure;
    };
    switch (value) {
        .object => |obj| return obj,
        else => {
            errmod.last_error = errmod.withKind(.invalid_json, std.fmt.allocPrint(alloc(), "{s} must contain a JSON object. The file was left untouched.", .{name}) catch "Config file must contain a JSON object.");
            return error.AidFailure;
        },
    }
}

/// Write a project JSON document atomically with mode 0600 and a trailing newline.
pub fn write(path: []const u8, document: Doc) error{AidFailure}!void {
    try storage.writeJsonAtomic(path, std.json.Value{ .object = document }, true, storage.PRIVATE_FILE_MODE);
}

/// True when the file exists.
pub fn exists(path: []const u8) error{AidFailure}!bool {
    return storage.exists(path);
}

/// Convenience: string field from a doc.
pub fn strField(doc: Doc, key: []const u8) ?[]const u8 {
    const v = doc.get(key) orelse return null;
    if (v != .string) return null;
    const s = std.mem.trim(u8, v.string, " \t\r\n");
    if (s.len == 0) return null;
    return s;
}
