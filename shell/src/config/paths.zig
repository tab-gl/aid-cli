//! config/paths.zig — platform directories (XDG/APPDATA reproduction).
//! Faithful port of rust/crates/aid-core/src/config/paths.rs.

const std = @import("std");
const main_mod = @import("../main.zig");
const errmod = @import("../err.zig");

const alloc = main_mod.a;

pub fn homeDir() ?[]const u8 {
    return envNonEmpty("HOME");
}

fn envNonEmpty(key: []const u8) ?[]const u8 {
    const v = std.process.getEnvVarOwned(alloc(), key) catch return null;
    if (v.len == 0) return null;
    return v;
}

/// The `aidc` configuration directory holding `tokens.json`.
pub fn configDir() error{AidFailure}![]const u8 {
    const base = envNonEmpty("XDG_CONFIG_HOME") orelse blk: {
        const home = homeDir() orelse {
            errmod.last_error = errmod.newError("Could not determine the configuration directory: no home directory found.");
            return error.AidFailure;
        };
        break :blk std.fmt.allocPrint(alloc(), "{s}/.config", .{home}) catch @panic("out of memory");
    };
    return std.fmt.allocPrint(alloc(), "{s}/aidc", .{base}) catch @panic("out of memory");
}

/// Path of the stored token file for the active profile.
pub fn tokensFile() error{AidFailure}![]const u8 {
    const dir = try configDir();
    const active = @import("profiles.zig").activeNameBestEffort(dir);
    return tokensFileFor(dir, active);
}

/// Path of the update-check cache file.
pub fn updateCacheFile() error{AidFailure}![]const u8 {
    const dir = try configDir();
    return std.fmt.allocPrint(alloc(), "{s}/update-check.json", .{dir}) catch @panic("out of memory");
}

pub fn tokensFileFor(config_dir: []const u8, profile: ?[]const u8) []const u8 {
    if (profile) |name| {
        if (name.len != 0 and !std.mem.eql(u8, name, "default")) {
            return std.fmt.allocPrint(alloc(), "{s}/profiles/{s}/tokens.json", .{ config_dir, name }) catch "";
        }
    }
    return std.fmt.allocPrint(alloc(), "{s}/tokens.json", .{config_dir}) catch "";
}

/// Resolve `path` against `root` and reject escapes (lexical + symlink walk).
/// Port of paths::ensure_within.
pub fn ensureWithin(root: []const u8, path: []const u8) error{AidFailure}![]const u8 {
    const resolved = if (std.mem.startsWith(u8, path, "/")) path else join(root, path);
    const normalized = normalizeLexically(resolved);
    const root_normalized = normalizeLexically(root);
    if (!startsWithPath(normalized, root_normalized)) {
        errmod.last_error = errmod.newError("Refusing to write outside the project directory.");
        return error.AidFailure;
    }
    // If root does not exist yet, only the lexical check can run.
    const canonical_root = std.fs.cwd().realpathAlloc(alloc(), root) catch return normalized;
    const relative = stripPrefix(normalized, root_normalized);
    var cursor = root_normalized;
    var it = std.mem.splitScalar(u8, relative, '/');
    while (it.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".")) continue;
        cursor = join(cursor, component);
        const meta = std.fs.cwd().statFile(cursor) catch |e| {
            if (e == error.FileNotFound) break;
            errmod.last_error = errmod.newError("Refusing to write outside the project directory.");
            return error.AidFailure;
        };
        _ = meta;
        const target = std.fs.cwd().realpathAlloc(alloc(), cursor) catch {
            errmod.last_error = errmod.newError("Refusing to write outside the project directory.");
            return error.AidFailure;
        };
        if (!startsWithPath(target, canonical_root)) {
            errmod.last_error = errmod.newError("Refusing to write outside the project directory.");
            return error.AidFailure;
        }
    }
    return normalized;
}

/// Lexically normalise `.` and `..` without touching the filesystem.
pub fn normalizeLexically(path: []const u8) []const u8 {
    const a = alloc();
    var out = std.ArrayList([]const u8).init(a);
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".")) continue;
        if (std.mem.eql(u8, component, "..")) {
            if (out.items.len > 0) {
                _ = out.pop();
            } else {
                out.append("..") catch {};
            }
        } else {
            out.append(component) catch {};
        }
    }
    if (out.items.len == 0) return "/";
    var result = std.ArrayList(u8).init(a);
    if (std.mem.startsWith(u8, path, "/")) result.append('/') catch {};
    for (out.items, 0..) |c, idx| {
        if (idx != 0 and !std.mem.startsWith(u8, path, "/")) result.append('/') catch {};
        if (idx != 0 and std.mem.startsWith(u8, path, "/")) result.append('/') catch {};
        result.appendSlice(c) catch {};
    }
    return result.items;
}

pub fn join(base: []const u8, part: []const u8) []const u8 {
    if (std.mem.endsWith(u8, base, "/")) {
        return std.fmt.allocPrint(alloc(), "{s}{s}", .{ base, part }) catch base;
    }
    return std.fmt.allocPrint(alloc(), "{s}/{s}", .{ base, part }) catch base;
}

pub fn startsWithPath(path: []const u8, prefix: []const u8) bool {
    if (std.mem.eql(u8, path, prefix)) return true;
    const p = if (std.mem.endsWith(u8, path, "/")) path else std.fmt.allocPrint(alloc(), "{s}/", .{path}) catch path;
    const q = if (std.mem.endsWith(u8, prefix, "/")) prefix else std.fmt.allocPrint(alloc(), "{s}/", .{prefix}) catch prefix;
    return std.mem.startsWith(u8, p, q);
}

fn stripPrefix(path: []const u8, prefix: []const u8) []const u8 {
    if (startsWithPath(path, prefix)) {
        if (std.mem.endsWith(u8, prefix, "/")) return path[prefix.len..];
        if (prefix.len < path.len and path[prefix.len] == '/') return path[prefix.len + 1 ..];
    }
    return path;
}

test "normalize lexically" {
    try std.testing.expectEqualStrings("/a/b", normalizeLexically("/a/./b/../b"));
    // Rust parity: PathBuf("/").pop() fails, so the ParentDir becomes a literal "..".
    try std.testing.expectEqualStrings("/..", normalizeLexically("/.."));
    try std.testing.expectEqualStrings("/a", normalizeLexically("/a/"));
}

test "config dir from env" {
    try std.testing.expect(std.mem.endsWith(u8, try configDir(), "/aidc"));
}
