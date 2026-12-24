//! util.zig — terminal sanitation, time formatting, environment probes.
//! Faithful port of rust/crates/aid-core/src/util.rs (offline surface).

const std = @import("std");
const main_mod = @import("main.zig");

const alloc = main_mod.a;

/// Strip ANSI escapes and control characters; keep printable text.
/// Port of util::sanitize_terminal_text.
pub fn sanitizeTerminalText(value: []const u8, preserve_newlines: bool) []const u8 {
    const a = alloc();
    var out = std.ArrayList(u8).init(a);
    var i: usize = 0;
    while (i < value.len) {
        const ch = value[i];
        if (ch == 0x1b) {
            if (i + 1 < value.len and value[i + 1] == '[') {
                i += 2;
                while (i < value.len and !(value[i] >= '@' and value[i] <= '~')) i += 1;
                if (i < value.len) i += 1;
                continue;
            } else if (i + 1 < value.len and value[i + 1] == ']') {
                i += 2;
                while (i < value.len and value[i] != 0x07) {
                    if (value[i] == 0x1b and i + 1 < value.len and value[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
                if (i < value.len) i += 1;
                continue;
            }
            i += 1;
            continue;
        }
        if (ch == '\n') {
            out.append(if (preserve_newlines) '\n' else ' ') catch break;
        } else if (ch == '\r' or ch == '\t') {
            if (!preserve_newlines or ch == '\t') out.append(' ') catch break;
        } else if (ch < 0x20 or ch == 0x7f) {
            // drop control chars
        } else {
            out.append(ch) catch break;
        }
        i += 1;
    }
    return out.items;
}

/// v1-style seconds label ("2.5" for 2500ms). Port of util::js_seconds.
pub fn jsSeconds(ms: i64) []const u8 {
    const whole = @divTrunc(ms, 1000);
    const fraction = @mod(ms, 1000);
    if (fraction == 0) {
        return std.fmt.allocPrint(alloc(), "{d}", .{whole}) catch "0";
    }
    var text = std.fmt.allocPrint(alloc(), "{d}.{d:0>3}", .{ whole, @as(u32, @intCast(fraction)) }) catch "0";
    // trim trailing zeros
    var len = text.len;
    while (len > 0 and text[len - 1] == '0') len -= 1;
    if (len > 0 and text[len - 1] == '.') len -= 1;
    return text[0..len];
}

pub fn nowMs() i64 {
    return std.time.milliTimestamp();
}

fn civilFromDays(days_since_epoch: i64) struct { y: i64, m: i64, d: i64 } {
    var z = days_since_epoch + 719468;
    const era = @divFloor(z, 146097);
    const doe: i64 = z - era * 146097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    var y = yoe + era * 400;
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const d = doy - @divTrunc(153 * mp + 2, 5) + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    if (m <= 2) y += 1;
    z = 0;
    return .{ .y = y, .m = m, .d = d };
}

/// ISO-8601 UTC with millisecond precision, matching util::format_iso8601.
pub fn formatIso8601(epoch_ms: i64) []const u8 {
    const a = alloc();
    const secs = @divFloor(epoch_ms, 1000);
    const ms_part: u32 = @intCast(@mod(epoch_ms, 1000));
    const days = @divFloor(secs, 86400);
    const rem = @mod(secs, 86400);
    const civil = civilFromDays(days);
    const hh = @divTrunc(rem, 3600);
    const mm = @divTrunc(@mod(rem, 3600), 60);
    const ss = @mod(rem, 60);
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        @as(u32, @intCast(civil.y)), @as(u32, @intCast(civil.m)), @as(u32, @intCast(civil.d)),
        @as(u32, @intCast(hh)), @as(u32, @intCast(mm)), @as(u32, @intCast(ss)), ms_part,
    }) catch "";
}

pub fn nowIso8601() []const u8 {
    return formatIso8601(nowMs());
}

/// Redact user:pass@ in URLs, preserving everything else. Port of
/// util::redact_url_credentials. Returns null when the value is not a URL.
pub fn redactUrlCredentials(raw: []const u8) ?[]const u8 {
    const a = alloc();
    const scheme_end = std.mem.indexOf(u8, raw, "://") orelse return null;
    if (scheme_end == 0) return null;
    const authority_start = scheme_end + 3;
    const authority_end = blk: {
        const slash = std.mem.indexOfAnyPos(u8, raw, authority_start, "/?#");
        break :blk slash orelse raw.len;
    };
    const authority = raw[authority_start..authority_end];
    const at = std.mem.lastIndexOfScalar(u8, authority, '@') orelse return raw;
    const userinfo = authority[0..at];
    const colon = std.mem.indexOfScalar(u8, userinfo, ':');
    const redacted_userinfo = if (colon) |c| userinfo[0..c] else userinfo;
    return std.fmt.allocPrint(a, "{s}://{s}@{s}{s}", .{
        raw[0..scheme_end], redacted_userinfo, authority[at + 1 ..], raw[authority_end..],
    }) catch null;
}

/// True if an executable named `name` is runnable on PATH.
/// Port of util::command_exists.
pub fn commandExists(name: []const u8) bool {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        return isExecutableFile(name);
    }
    const found = findCommand(name);
    return found != null;
}

fn isExecutableFile(path: []const u8) bool {
    const stat = std.fs.cwd().statFile(path) catch return false;
    if (stat.kind != .file) return false;
    const st_mode = stat.mode;
    return (st_mode & 0o111) != 0;
}

/// First PATH match for `name`, mirroring util::find_command.
pub fn findCommand(name: []const u8) ?[]const u8 {
    const a = alloc();
    const path_env = std.process.getEnvVarOwned(a, "PATH") catch return null;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name }) catch continue;
        if (isExecutableFile(candidate)) return candidate;
    }
    return null;
}

/// Every PATH match for `name` (installation.path check uses the count).
pub fn findCommands(name: []const u8) [][]const u8 {
    const a = alloc();
    var out = std.ArrayList([]const u8).init(a);
    const path_env = std.process.getEnvVarOwned(a, "PATH") catch return out.items;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name }) catch continue;
        if (isExecutableFile(candidate)) out.append(candidate) catch break;
    }
    return out.items;
}

/// Detect how the CLI was installed from the executable path. Port of
/// util::detect_install_source.
pub fn detectInstallSource(exe: ?[]const u8) []const u8 {
    const p = exe orelse return "unknown";
    // Rust parity: replace backslashes, lowercase, then classify by path.
    const replaced = std.mem.replaceOwned(u8, alloc(), p, "\\", "/") catch p;
    const lower = std.ascii.allocLowerString(alloc(), replaced) catch replaced;
    if (std.mem.indexOf(u8, lower, "/node_modules/") != null and
        (std.mem.indexOf(u8, lower, "/@tab-gl/aid-cli/") != null or std.mem.indexOf(u8, lower, "/ace-id-cli/") != null))
    {
        return "npm";
    } else if (std.mem.indexOf(u8, lower, "/.cargo/bin/") != null) {
        return "cargo";
    } else if (std.mem.indexOf(u8, lower, "/cellar/aid-cli/") != null or
        std.mem.indexOf(u8, lower, "/homebrew/cellar/aid-cli/") != null or
        std.mem.indexOf(u8, lower, "/linuxbrew/cellar/aid-cli/") != null or
        std.mem.indexOf(u8, lower, "/cellar/aid/") != null or
        std.mem.indexOf(u8, lower, "/homebrew/cellar/aid/") != null or
        std.mem.indexOf(u8, lower, "/linuxbrew/cellar/aid/") != null)
    {
        return "homebrew";
    } else if (std.mem.indexOf(u8, lower, "/scoop/apps/aid-cli/") != null or
        std.mem.indexOf(u8, lower, "/scoop/apps/aid/") != null or
        std.mem.indexOf(u8, lower, "/scoop/shims/") != null)
    {
        return "scoop";
    }
    return "standalone";
}

/// Current executable path, when resolvable.
pub fn currentExe() ?[]const u8 {
    const a = alloc();
    return std.fs.selfExePathAlloc(a) catch null;
}
