//! auth_token.zig — read-only inspection of the stored session.
//!
//! Port of `aid-core` auth/token.rs pieces needed by `aid doctor`: the
//! TokenInspection variants, Tokens parsing/validation (from_json +
//! validated), belongs_to issuer matching, lock_path_for and the flock-based
//! is_lock_held probe. Strictly read-only: nothing here writes or locks.

const std = @import("std");
const builtin = @import("builtin");
const main_mod = @import("main.zig");
const errmod = @import("err.zig");
const storage = @import("config/storage.zig");

const alloc = main_mod.a;

/// Parsed token document. Only metadata is ever surfaced; access_token stays
/// in memory solely for the authenticated probe's Bearer header.
pub const Tokens = struct {
    access_token: []const u8,
    refresh_token: ?[]const u8 = null,
    id_token: ?[]const u8 = null,
    token_type: ?[]const u8 = null,
    scope: ?[]const u8 = null,
    expires_at: ?i64 = null,
    issuer: ?[]const u8 = null,

    /// Rust parity: v1 sessions carry no issuer and are accepted anywhere;
    /// v2 sessions are pinned (trailing slashes stripped on both sides).
    pub fn belongsTo(self: Tokens, issuer: []const u8) bool {
        const stored = self.issuer orelse return true;
        return std.mem.eql(u8, trimTrailingSlash(stored), trimTrailingSlash(issuer));
    }
};

fn trimTrailingSlash(value: []const u8) []const u8 {
    var end = value.len;
    while (end > 0 and value[end - 1] == '/') end -= 1;
    return value[0..end];
}

pub const Inspection = union(enum) {
    missing,
    invalid_file_type,
    unreadable: []const u8,
    invalid_json,
    invalid_data,
    valid: Tokens,
};

/// Port of token::inspect_from — read the file (symlink-checked), parse,
/// validate types the same way v1 does.
pub fn inspectFrom(file: []const u8) Inspection {
    const raw = storage.readToStringChecked(file) catch {
        // readToStringChecked reports INVALID_FILE_TYPE through last_error.kind
        // for symlinks and non-regular files (TokenInspection::InvalidFileType).
        if (errmod.last_error) |le| {
            if (le.kind == .invalid_file_type) return .invalid_file_type;
            return .{ .unreadable = le.message };
        }
        return .{ .unreadable = "unreadable" };
    };
    if (raw == null) return .missing;

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc(), raw.?, .{}) catch {
        return .invalid_json;
    };
    switch (tokensFromJson(parsed)) {
        .ok => |tokens| return .{ .valid = tokens },
        .err => return .invalid_data,
    }
}

pub const FromJsonResult = union(enum) {
    ok: Tokens,
    err,
};

fn isStringField(value: std.json.Value, key: []const u8) bool {
    switch (value) {
        .object => |obj| {
            if (obj.get(key)) |field| {
                return field == .string;
            }
            return true; // absent fields are fine
        },
        else => return false,
    }
}

/// Port of Tokens::from_json + validated.
pub fn tokensFromJson(value: std.json.Value) FromJsonResult {
    switch (value) {
        .object => |obj| {
            for ([_][]const u8{ "access_token", "refresh_token", "id_token", "token_type", "scope" }) |key| {
                if (!isStringField(value, key)) return .err;
            }
            const access_value = obj.get("access_token") orelse return .err;
            if (access_value != .string) return .err;
            var tokens = Tokens{
                .access_token = access_value.string,
                .refresh_token = optString(obj, "refresh_token"),
                .id_token = optString(obj, "id_token"),
                .token_type = optString(obj, "token_type"),
                .scope = optString(obj, "scope"),
                .issuer = optString(obj, "issuer"),
            };
            if (obj.get("expires_at")) |exp| {
                switch (exp) {
                    .integer => |n| {
                        if (n <= 0) return .err;
                        tokens.expires_at = n;
                    },
                    .float => |f| {
                        // Accept integral floats (e.g. 1.7e12), reject fractions.
                        if (!std.math.isFinite(f) or f <= 0.0 or @floor(f) != f) return .err;
                        if (f >= @as(f64, @floatFromInt(std.math.maxInt(i64)))) return .err;
                        tokens.expires_at = @intFromFloat(f);
                    },
                    else => return .err,
                }
            }
            // validated(): trim access_token; must be non-empty.
            const trimmed = std.mem.trim(u8, tokens.access_token, " \t\r\n");
            if (trimmed.len == 0) return .err;
            tokens.access_token = trimmed;
            if (tokens.expires_at) |exp| {
                if (exp <= 0) return .err;
            }
            return .{ .ok = tokens };
        },
        else => return .err,
    }
}

fn optString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return v.string;
    }
    return null;
}

/// Port of token::lock_path_for — `<file>.lock`.
pub fn lockPathFor(file: []const u8) []const u8 {
    return std.fmt.allocPrint(alloc(), "{s}.lock", .{file}) catch file;
}

const LockProbe = union(enum) { free, held, unknown };

/// Port of token::is_lock_held: open the lock file read-only and try an
/// exclusive lock (flock on POSIX, LockFileEx on Windows). Never creates the
/// lock file. `unknown` when the probe cannot run.
pub fn isLockHeld(lock: []const u8) LockProbe {
    const meta = statNoFollow(lock) orelse return .unknown;
    if (!meta.is_file) return .unknown;
    const file = std.fs.cwd().openFile(lock, .{ .mode = .read_only }) catch return .unknown;
    defer file.close();
    if (builtin.os.tag == .windows) {
        const w = std.os.windows;
        var io_status_block: w.IO_STATUS_BLOCK = undefined;
        const range_off: w.LARGE_INTEGER = 0;
        const range_len: w.LARGE_INTEGER = 1;
        w.LockFile(file.handle, null, null, null, &io_status_block, &range_off, &range_len, null, w.TRUE, w.TRUE) catch |err| switch (err) {
            error.WouldBlock => return .held,
            else => return .unknown,
        };
        w.UnlockFile(file.handle, &io_status_block, &range_off, &range_len, null) catch {};
        return .free;
    }
    const got = file.tryLock(.exclusive) catch return .unknown;
    if (!got) return .held;
    file.unlock();
    return .free;
}

pub const StatInfo = struct {
    is_symlink: bool,
    is_dir: bool,
    is_file: bool,
    mode: u32,
};

/// lstat via fstatat(AT.SYMLINK_NOFOLLOW) on POSIX, GetFileAttributesW on
/// Windows (which reports reparse points without following them). Mirrors Rust
/// fs::symlink_metadata.
pub fn statNoFollow(path: []const u8) ?StatInfo {
    if (builtin.os.tag == .windows) {
        const w = std.unicode.utf8ToUtf16LeAllocZ(alloc(), path) catch return null;
        const attrs = std.os.windows.GetFileAttributesW(w) catch return null;
        const is_dir = (attrs & std.os.windows.FILE_ATTRIBUTE_DIRECTORY) != 0;
        const is_reparse = (attrs & std.os.windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0;
        const readonly = (attrs & std.os.windows.FILE_ATTRIBUTE_READONLY) != 0;
        return StatInfo{
            .is_symlink = is_reparse,
            .is_dir = is_dir,
            .is_file = !is_dir and !is_reparse,
            .mode = if (readonly) 0o444 else 0o644,
        };
    }
    const pathz = alloc().dupeZ(u8, path) catch return null;
    const st = std.posix.fstatatZ(std.posix.AT.FDCWD, pathz, std.posix.AT.SYMLINK_NOFOLLOW) catch return null;
    const mode: u32 = @intCast(st.mode);
    return StatInfo{
        .is_symlink = std.posix.S.ISLNK(mode),
        .is_dir = std.posix.S.ISDIR(mode),
        .is_file = std.posix.S.ISREG(mode),
        .mode = mode & 0o777,
    };
}

test "belongs_to ignores trailing slashes and accepts unpinned sessions" {
    var unpinned = Tokens{ .access_token = "a" };
    try std.testing.expect(unpinned.belongsTo("https://x.example"));
    var pinned = Tokens{ .access_token = "a", .issuer = "https://x.example/" };
    try std.testing.expect(pinned.belongsTo("https://x.example"));
    try std.testing.expect(!pinned.belongsTo("https://y.example"));
}

test "token json validation" {
    const good = std.json.parseFromSliceLeaky(std.json.Value, alloc(),
        \\{"access_token":"tok","expires_at":1.7e12,"issuer":"https://i"}
    , .{}) catch unreachable;
    switch (tokensFromJson(good)) {
        .ok => |t| {
            try std.testing.expectEqual(@as(i64, 1_700_000_000_000), t.expires_at.?);
        },
        .err => return error.TestExpectedEqual,
    }
    const bad = std.json.parseFromSliceLeaky(std.json.Value, alloc(),
        \\{"access_token":42}
    , .{}) catch unreachable;
    switch (tokensFromJson(bad)) {
        .ok => return error.TestExpectedEqual,
        .err => {},
    }
    const empty = std.json.parseFromSliceLeaky(std.json.Value, alloc(),
        \\{"access_token":"   "}
    , .{}) catch unreachable;
    switch (tokensFromJson(empty)) {
        .ok => return error.TestExpectedEqual,
        .err => {},
    }
}
