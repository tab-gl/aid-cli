//! doctor/checks_auth_net.zig — authentication, network, and update checks
//! (strictly read-only). Port of doctor/checks/auth_net.rs.
//!
//! Network probes run through the core `PROBE:GET` / `PROBE:GET:FETCH`
//! conventions: no token refresh, no clear-on-401, no cache writes.

const std = @import("std");
const main_mod = @import("../main.zig");
const doctor = @import("mod.zig");
const context_mod = @import("context.zig");
const util = @import("../util.zig");
const config_mod = @import("../config/config.zig");
const storage = @import("../config/storage.zig");
const errmod = @import("../err.zig");
const ffi = @import("../ffi.zig");
const auth_token = @import("../auth_token.zig");
const repair = @import("repair.zig");

const alloc = main_mod.a;
const CheckResult = doctor.CheckResult;
const DoctorContext = context_mod.DoctorContext;
const Tokens = auth_token.Tokens;

const CheckList = std.ArrayList(CheckResult);

const CHECK_INTERVAL_MS: i64 = 24 * 60 * 60 * 1000;
pub const DEFAULT_RELEASE_URL = "https://api.github.com/repos/tab-gl/aid-cli/releases/latest";

pub fn checkAuth(ctx: *const DoctorContext) CheckList {
    var results = CheckList.init(alloc());
    const tokens_path = ctx.tokensFile() orelse {
        results.append(CheckResult.skipped(
            "auth.session",
            "auth",
            "Stored session",
            "Skipped because configuration directory is unavailable.",
        )) catch {};
        return results;
    };

    const inspection = auth_token.inspectFrom(tokens_path);
    const session_check = switch (inspection) {
        .missing => blk: {
            var check = CheckResult.warning(
                "auth.session",
                "auth",
                "Stored session",
                "Not signed in (no tokens.json found).",
            );
            check.remediation = "Run `aid login` to authenticate.";
            break :blk check;
        },
        .invalid_file_type => blk: {
            var check = CheckResult.fail(
                "auth.session",
                "auth",
                "Stored session",
                "tokens.json is a symlink or non-regular file.",
            );
            check.remediation = "Remove the unsafe symlink manually and run `aid login`.";
            break :blk check;
        },
        .unreadable => |msg| blk: {
            const message = std.fmt.allocPrint(alloc(), "Could not read tokens.json: {s}", .{msg}) catch "Could not read tokens.json.";
            break :blk CheckResult.fail("auth.session", "auth", "Stored session", message);
        },
        .invalid_json, .invalid_data => blk: {
            var check = CheckResult.fail(
                "auth.session",
                "auth",
                "Stored session",
                "Stored session is invalid or corrupted.",
            );
            check.remediation = "Run `aid login` to create a fresh session.";
            break :blk check;
        },
        .valid => |tokens| checkValidSession(ctx, tokens),
    };
    results.append(session_check) catch {};
    results.append(checkTokenPermissions(tokens_path)) catch {};
    results.append(checkSessionLock(auth_token.lockPathFor(tokens_path))) catch {};
    return results;
}

fn checkValidSession(ctx: *const DoctorContext, tokens: Tokens) CheckResult {
    const now = util.nowMs();
    const has_refresh = tokens.refresh_token != null;
    const issuer_match = if (ctx.config) |cfg| tokens.belongsTo(cfg.issuer) else true;
    const leeway = if (ctx.config) |cfg| cfg.refresh_leeway_ms else 60 * 1000;

    var check = if (!issuer_match) blk: {
        const stored = tokens.issuer orelse "(unknown)";
        const active = if (ctx.config) |c| c.issuer else "(unknown)";
        var c = CheckResult.fail(
            "auth.session",
            "auth",
            "Stored session",
            std.fmt.allocPrint(alloc(), "Session belongs to {s}, but active issuer is {s}.", .{ stored, active }) catch "Session issuer mismatch.",
        );
        c.remediation = "Run `aid login` for the active issuer or update AIDC_ISSUER.";
        break :blk c;
    } else if (tokens.expires_at) |expires_at| blk2: {
        if (expires_at <= now and !has_refresh) {
            var c = CheckResult.fail(
                "auth.session",
                "auth",
                "Stored session",
                "Access token is expired and no refresh token is stored.",
            );
            c.remediation = "Run `aid login` to sign in again.";
            break :blk2 c;
        } else if (expires_at <= now) {
            var c = CheckResult.warning(
                "auth.session",
                "auth",
                "Stored session",
                "Access token is expired; a refresh token is available (not refreshed in read-only mode).",
            );
            c.remediation = "Run `aid test-auth` or any API command to refresh automatically.";
            break :blk2 c;
        } else if (now +| leeway >= expires_at) {
            break :blk2 CheckResult.warning(
                "auth.session",
                "auth",
                "Stored session",
                "Access token expires soon.",
            );
        } else {
            const remaining_min = @divTrunc(expires_at - now, 60_000);
            break :blk2 CheckResult.pass(
                "auth.session",
                "auth",
                "Stored session",
                std.fmt.allocPrint(alloc(), "Valid session (expires in ~{d}m).", .{remaining_min}) catch "Valid session.",
            );
        }
    } else if (has_refresh) blk3: {
        break :blk3 CheckResult.warning(
            "auth.session",
            "auth",
            "Stored session",
            "Stored session has no expiry timestamp; a refresh token is present.",
        );
    } else blk4: {
        break :blk4 CheckResult.warning(
            "auth.session",
            "auth",
            "Stored session",
            "Stored session has no expiry timestamp or refresh token.",
        );
    };

    // Metadata only — never emit token values.
    check.putEvidence("has_refresh_token", .{ .bool = has_refresh });
    check.putEvidence("has_id_token", .{ .bool = tokens.id_token != null });
    check.putEvidence("issuer", .{ .string = tokens.issuer orelse "(unpinned legacy v1)" });
    if (tokens.scope) |scope| {
        check.putEvidence("scope", .{ .string = scope });
    }
    if (tokens.expires_at) |expires_at| {
        check.putEvidence("expires_at", .{ .string = util.formatIso8601(expires_at) });
    }
    return check;
}

fn octal(mode: u32) []const u8 {
    return std.fmt.allocPrint(alloc(), "{o:0>4}", .{mode}) catch "0000";
}

fn checkTokenPermissions(path: []const u8) CheckResult {
    const info = auth_token.statNoFollow(path) orelse {
        _ = std.fs.cwd().access(path, .{}) catch {
            return CheckResult.skipped(
                "auth.token_permissions",
                "auth",
                "Token storage permissions",
                "No token file present.",
            );
        };
        return CheckResult.fail(
            "auth.token_permissions",
            "auth",
            "Token storage permissions",
            "Could not inspect tokens.json.",
        );
    };
    if (info.is_symlink or !info.is_file) {
        return CheckResult.skipped(
            "auth.token_permissions",
            "auth",
            "Token storage permissions",
            "Skipped because tokens.json is not a regular file.",
        );
    }
    if (info.mode & 0o077 != 0) {
        var check = CheckResult.warning(
            "auth.token_permissions",
            "auth",
            "Token storage permissions",
            std.fmt.allocPrint(alloc(), "Token file mode is {s}; expected 0600.", .{octal(info.mode)}) catch "Token file has loose permissions.",
        );
        check.putEvidence("mode", .{ .string = octal(info.mode) });
        check.putEvidence("expected_mode", .{ .string = "0600" });
        check.remediation = "Run `aid doctor --fix` or `chmod 0600` on tokens.json.";
        check.putRepair(repair.FIX_TOKEN_PERMISSIONS);
        return check;
    }
    var check = CheckResult.pass(
        "auth.token_permissions",
        "auth",
        "Token storage permissions",
        std.fmt.allocPrint(alloc(), "Mode {s}.", .{octal(info.mode)}) catch "Token file permissions OK.",
    );
    check.putEvidence("mode", .{ .string = octal(info.mode) });
    return check;
}

fn checkSessionLock(lock: []const u8) CheckResult {
    const info = auth_token.statNoFollow(lock) orelse {
        _ = std.fs.cwd().access(lock, .{}) catch {
            return CheckResult.pass(
                "auth.session_lock",
                "auth",
                "Session lock",
                "No lock file present.",
            );
        };
        return CheckResult.warning(
            "auth.session_lock",
            "auth",
            "Session lock",
            "Could not inspect session lock.",
        );
    };
    if (info.is_symlink or !info.is_file) {
        var check = CheckResult.fail(
            "auth.session_lock",
            "auth",
            "Session lock",
            "tokens.json.lock is a symlink or non-regular file.",
        );
        check.remediation = "Remove the unsafe symlink manually.";
        return check;
    }
    if (info.mode & 0o077 != 0) {
        var check = CheckResult.warning(
            "auth.session_lock",
            "auth",
            "Session lock",
            std.fmt.allocPrint(alloc(), "Lock file mode is {s}; expected 0600.", .{octal(info.mode)}) catch "Lock file has loose permissions.",
        );
        check.putEvidence("mode", .{ .string = octal(info.mode) });
        check.remediation = "Run `aid doctor --fix` to restrict lock file permissions.";
        check.putRepair(repair.FIX_LOCK_PERMISSIONS);
        return check;
    }
    switch (auth_token.isLockHeld(lock)) {
        .held => return CheckResult.warning(
            "auth.session_lock",
            "auth",
            "Session lock",
            "Session lock is currently held by another `aid` process.",
        ),
        .free => return CheckResult.pass(
            "auth.session_lock",
            "auth",
            "Session lock",
            "Session lock is free.",
        ),
        .unknown => return CheckResult.pass(
            "auth.session_lock",
            "auth",
            "Session lock",
            "Lock file exists (status could not be probed).",
        ),
    }
}

pub fn checkNetwork(ctx: *const DoctorContext) CheckList {
    var results = CheckList.init(alloc());
    if (ctx.offline) {
        results.append(CheckResult.skipped(
            "network.issuer_reachability",
            "network",
            "Issuer reachability",
            "Skipped in offline mode.",
        )) catch {};
        results.append(CheckResult.skipped(
            "network.api_session",
            "network",
            "API session check",
            "Skipped in offline mode.",
        )) catch {};
        return results;
    }

    const config = ctx.config orelse {
        results.append(CheckResult.skipped(
            "network.issuer_reachability",
            "network",
            "Issuer reachability",
            "Skipped because runtime configuration is invalid.",
        )) catch {};
        results.append(CheckResult.skipped(
            "network.api_session",
            "network",
            "API session check",
            "Skipped because runtime configuration is invalid.",
        )) catch {};
        return results;
    };

    const timeout_ms = @min(config.request_timeout_ms, 5000);
    const discovery_url = std.fmt.allocPrint(alloc(), "{s}/.well-known/openid-configuration", .{config.issuer}) catch config.issuer;
    const started = std.time.milliTimestamp();
    const probe = ffi.apiProbeGet(discovery_url);
    const latency_ms: i64 = std.time.milliTimestamp() - started;

    const tls = blk: {
        const parsed = config_mod.parseUrl(config.issuer);
        break :blk parsed != null and std.mem.eql(u8, parsed.?.scheme, "https");
    };

    const reachable_check = renderDiscoveryProbe(probe, timeout_ms, latency_ms, tls);
    results.append(reachable_check) catch {};

    results.append(probeApiSession(ctx, config)) catch {};
    return results;
}

fn probeValue(probe: ffi.CallResult, key: []const u8) ?std.json.Value {
    switch (probe.json) {
        .object => |obj| return obj.get(key),
        else => return null,
    }
}

fn probeString(probe: ffi.CallResult, key: []const u8) ?[]const u8 {
    if (probeValue(probe, key)) |v| {
        if (v == .string) return v.string;
    }
    return null;
}

fn probeStatus(probe: ffi.CallResult) ?i64 {
    if (probeValue(probe, "status")) |v| {
        if (v == .integer) return v.integer;
    }
    return null;
}

fn renderDiscoveryProbe(probe: ffi.CallResult, timeout_ms: i64, latency_ms: i64, tls: bool) CheckResult {
    const addEvidence = struct {
        fn apply(check: *CheckResult, status: ?i64, latency: i64, is_tls: bool) void {
            if (status) |s| check.putEvidence("status", .{ .integer = s });
            check.putEvidence("latency_ms", .{ .integer = latency });
            check.putEvidence("tls", .{ .bool = is_tls });
        }
    }.apply;

    if (probe.ok()) {
        const status = probeStatus(probe) orelse 0;
        var check = if (status >= 200 and status < 300)
            CheckResult.pass(
                "network.issuer_reachability",
                "network",
                "Issuer reachability",
                std.fmt.allocPrint(alloc(), "Reachable (HTTP {d}, {d}ms).", .{ status, latency_ms }) catch "Issuer reachable.",
            )
        else if (status == 404)
            CheckResult.warning(
                "network.issuer_reachability",
                "network",
                "Issuer reachability",
                std.fmt.allocPrint(alloc(), "Issuer responded HTTP 404 on discovery endpoint ({d}ms).", .{latency_ms}) catch "Issuer discovery returned 404.",
            )
        else
            CheckResult.fail(
                "network.issuer_reachability",
                "network",
                "Issuer reachability",
                std.fmt.allocPrint(alloc(), "Issuer returned HTTP {d} ({d}ms).", .{ status, latency_ms }) catch "Issuer returned an unexpected status.",
            );
        if (status >= 300 and status != 404) {
            check.remediation = "Verify AIDC_ISSUER and your network or proxy settings.";
        }
        addEvidence(&check, status, latency_ms, tls);
        return check;
    }

    if (probeString(probe, "probe_error")) |kind| {
        if (std.mem.eql(u8, kind, "timeout")) {
            var check = CheckResult.fail(
                "network.issuer_reachability",
                "network",
                "Issuer reachability",
                std.fmt.allocPrint(alloc(), "Timed out after {s}s.", .{util.jsSeconds(timeout_ms)}) catch "Issuer probe timed out.",
            );
            check.remediation = "Check connectivity, firewall/proxy settings, or increase AIDC_REQUEST_TIMEOUT_MS.";
            return check;
        }
        if (std.mem.eql(u8, kind, "redirect")) {
            var check = CheckResult.fail(
                "network.issuer_reachability",
                "network",
                "Issuer reachability",
                "Issuer redirected unexpectedly (refused).",
            );
            check.remediation = "Verify AIDC_ISSUER points directly at the canonical issuer URL.";
            return check;
        }
        if (std.mem.eql(u8, kind, "body_too_large")) {
            return CheckResult.warning(
                "network.issuer_reachability",
                "network",
                "Issuer reachability",
                "Discovery response exceeded size limit.",
            );
        }
        const message = probeString(probe, "message") orelse "transport failure";
        var check = CheckResult.fail(
            "network.issuer_reachability",
            "network",
            "Issuer reachability",
            std.fmt.allocPrint(alloc(), "Could not reach issuer: {s}", .{message}) catch "Could not reach issuer.",
        );
        check.remediation = "Check DNS, TLS, connectivity, and proxy environment variables.";
        return check;
    }

    // Config/core error envelope — treat as transport failure.
    var check = CheckResult.fail(
        "network.issuer_reachability",
        "network",
        "Issuer reachability",
        "Could not reach issuer: probe failed.",
    );
    check.remediation = "Check DNS, TLS, connectivity, and proxy environment variables.";
    return check;
}

/// Read-only /me probe only when a non-expired token for this issuer exists.
/// Never refreshes tokens; the PROBE convention never clears them on 401.
fn probeApiSession(ctx: *const DoctorContext, config: config_mod.Config) CheckResult {
    const tokens_path = ctx.tokensFile() orelse {
        return CheckResult.skipped(
            "network.api_session",
            "network",
            "API session check",
            "Skipped because configuration directory is unavailable.",
        );
    };
    const tokens = switch (auth_token.inspectFrom(tokens_path)) {
        .valid => |t| t,
        else => {
            return CheckResult.skipped(
                "network.api_session",
                "network",
                "API session check",
                "Skipped (no valid local session).",
            );
        },
    };
    if (!tokens.belongsTo(config.issuer)) {
        return CheckResult.skipped(
            "network.api_session",
            "network",
            "API session check",
            "Skipped (stored session belongs to another issuer).",
        );
    }
    if (tokens.expires_at) |expires_at| {
        if (expires_at <= util.nowMs()) {
            return CheckResult.skipped(
                "network.api_session",
                "network",
                "API session check",
                "Skipped (access token expired; doctor does not refresh tokens).",
            );
        }
    }
    if (!resolveApiUrlOk(config, "/me")) {
        return CheckResult.fail(
            "network.api_session",
            "network",
            "API session check",
            "Could not resolve /me against AIDC_ISSUER.",
        );
    }

    const started = std.time.milliTimestamp();
    const probe = ffi.apiProbeGet("/me");
    const latency_ms: i64 = std.time.milliTimestamp() - started;

    if (probe.ok()) {
        const status = probeStatus(probe) orelse 0;
        if (status >= 200 and status < 300) {
            var check = CheckResult.pass(
                "network.api_session",
                "network",
                "API session check",
                std.fmt.allocPrint(alloc(), "Session accepted by /me (HTTP {d}, {d}ms).", .{ status, latency_ms }) catch "Session accepted by /me.",
            );
            check.putEvidence("status", .{ .integer = status });
            check.putEvidence("latency_ms", .{ .integer = latency_ms });
            if (probeValue(probe, "body_json")) |body| {
                if (body == .object) {
                    if (body.object.get("sub")) |sub| {
                        if (sub == .string) check.putEvidence("sub", .{ .string = sub.string });
                    }
                }
            }
            return check;
        }
        if (status == 401) {
            var check = CheckResult.fail(
                "network.api_session",
                "network",
                "API session check",
                "Server rejected the access token (HTTP 401; local session left untouched).",
            );
            check.putEvidence("status", .{ .integer = status });
            check.remediation = "Run `aid login` to refresh your credentials.";
            return check;
        }
        var check = CheckResult.warning(
            "network.api_session",
            "network",
            "API session check",
            std.fmt.allocPrint(alloc(), "/me returned HTTP {d} ({d}ms).", .{ status, latency_ms }) catch "/me returned an unexpected status.",
        );
        check.putEvidence("status", .{ .integer = status });
        return check;
    }

    if (probeString(probe, "probe_error")) |kind| {
        if (std.mem.eql(u8, kind, "timeout")) {
            return CheckResult.warning(
                "network.api_session",
                "network",
                "API session check",
                "Timed out querying /me.",
            );
        }
        if (std.mem.eql(u8, kind, "redirect")) {
            return CheckResult.fail(
                "network.api_session",
                "network",
                "API session check",
                "/me redirected unexpectedly (credentials not forwarded).",
            );
        }
        if (std.mem.eql(u8, kind, "body_too_large")) {
            return CheckResult.warning(
                "network.api_session",
                "network",
                "API session check",
                "/me response exceeded size limit.",
            );
        }
        const message = probeString(probe, "message") orelse "transport failure";
        return CheckResult.warning(
            "network.api_session",
            "network",
            "API session check",
            std.fmt.allocPrint(alloc(), "Could not reach /me: {s}", .{message}) catch "Could not reach /me.",
        );
    }
    return CheckResult.warning(
        "network.api_session",
        "network",
        "API session check",
        "Could not reach /me: probe failed.",
    );
}

/// Containment check port of api/url.rs resolve_api_url (decision only).
/// The joined URL inherits the issuer origin by construction, so the decision
/// reduces to: relative-looking path, dot segments resolved, result inside the
/// issuer base directory.
pub fn resolveApiUrlOk(config: config_mod.Config, request_path: []const u8) bool {
    const raw_path = std.mem.trim(u8, request_path, " \t\r\n");
    if (raw_path.len == 0) return false;
    if (looksAbsolute(raw_path) or std.mem.startsWith(u8, raw_path, "//")) return false;

    const scheme_end = std.mem.indexOf(u8, config.issuer, "://") orelse return false;
    const rest = config.issuer[scheme_end + 3 ..];
    var authority_end = rest.len;
    for (rest, 0..) |ch, i| {
        if (ch == '/' or ch == '?' or ch == '#') {
            authority_end = i;
            break;
        }
    }
    const after_authority = rest[authority_end..];
    const path_end = std.mem.indexOfAny(u8, after_authority, "?#") orelse after_authority.len;
    var base_path = after_authority[0..path_end];
    while (base_path.len > 0 and base_path[base_path.len - 1] == '/') base_path = base_path[0 .. base_path.len - 1];
    const base_dir = if (base_path.len == 0) "/" else std.fmt.allocPrint(alloc(), "{s}/", .{base_path}) catch return false;

    const relative = std.mem.trimLeft(u8, raw_path, "/");
    const joined = std.fmt.allocPrint(alloc(), "{s}{s}", .{ base_dir, relative }) catch return false;
    const normalized = normalizeDotSegments(joined) orelse return false;
    if (!std.mem.startsWith(u8, normalized, base_dir)) return false;
    return true;
}

fn looksAbsolute(value: []const u8) bool {
    if (value.len == 0) return false;
    const first = value[0];
    const is_alpha = (first >= 'a' and first <= 'z') or (first >= 'A' and first <= 'Z');
    if (!is_alpha) return false;
    for (value[1..]) |ch| {
        switch (ch) {
            'a'...'z', 'A'...'Z', '0'...'9', '+', '-', '.' => continue,
            ':' => return true,
            else => return false,
        }
    }
    return false;
}

/// Resolve `.` and `..` segments lexically; null when traversal escapes.
fn normalizeDotSegments(path: []const u8) ?[]const u8 {
    var stack = std.ArrayList([]const u8).init(alloc());
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (std.mem.eql(u8, segment, ".") or segment.len == 0) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (stack.items.len == 0) return null;
            _ = stack.pop();
            continue;
        }
        stack.append(segment) catch return null;
    }
    var out = std.ArrayList(u8).init(alloc());
    out.append('/') catch return null;
    for (stack.items, 0..) |segment, i| {
        out.appendSlice(segment) catch return null;
        if (i + 1 < stack.items.len) out.append('/') catch return null;
    }
    if (stack.items.len == 0) out.append('/') catch return null;
    return out.items;
}

pub const UpdateCache = struct {
    checked_at_ms: i64,
    latest: ?[]const u8,
};

pub fn shouldCheck(cache: ?UpdateCache, now_ms: i64) bool {
    const c = cache orelse return true;
    const age = now_ms - c.checked_at_ms;
    return !(age >= 0 and age < CHECK_INTERVAL_MS);
}

/// Port of update.rs parse_version (strict x.y.z, optional v prefix).
pub fn parseVersion(raw: []const u8) ?[3]u64 {
    var trimmed = std.mem.trim(u8, raw, " \t\r\n");
    trimmed = if (trimmed.len > 0 and trimmed[0] == 'v') trimmed[1..] else trimmed;
    var parts = std.mem.splitScalar(u8, trimmed, '.');
    var out: [3]u64 = undefined;
    for (0..3) |i| {
        const part = parts.next() orelse return null;
        if (part.len == 0) return null;
        for (part) |b| {
            if (b < '0' or b > '9') return null;
        }
        out[i] = std.fmt.parseInt(u64, part, 10) catch return null;
    }
    if (parts.next() != null) return null;
    return out;
}

/// Port of update.rs parse_version_with_prerelease.
pub fn parseVersionWithPrerelease(raw: []const u8) ?[4]u64 {
    var trimmed = std.mem.trim(u8, raw, " \t\r\n");
    trimmed = if (trimmed.len > 0 and trimmed[0] == 'v') trimmed[1..] else trimmed;
    const without_build = if (std.mem.indexOfScalar(u8, trimmed, '+')) |idx| trimmed[0..idx] else trimmed;
    var core = without_build;
    var is_pre: u64 = 0;
    if (std.mem.indexOfScalar(u8, without_build, '-')) |idx| {
        const pre = without_build[idx + 1 ..];
        if (pre.len == 0) return null;
        core = without_build[0..idx];
        is_pre = 1;
    }
    const triple = parseVersion(core) orelse return null;
    return .{ triple[0], triple[1], triple[2], is_pre };
}

/// Port of update.rs is_newer: stable latest strictly newer than current.
pub fn isNewer(latest: []const u8, current: []const u8) bool {
    const l = parseVersion(latest) orelse return false;
    const c = parseVersionWithPrerelease(current) orelse return false;
    return l[0] > c[0] or (l[0] == c[0] and (l[1] > c[1] or (l[1] == c[1] and (l[2] > c[2] or (l[2] == c[2] and c[3] == 1)))));
}

pub fn checkUpdates(ctx: *const DoctorContext) CheckList {
    var results = CheckList.init(alloc());
    var cached: ?UpdateCache = null;

    if (ctx.updateCacheFile()) |cache_path| {
        const cache_check = blk: {
            const raw = storage.readToStringChecked(cache_path) catch {
                if (errmod.last_error) |le| {
                    if (le.kind == .invalid_file_type) {
                        var c = CheckResult.fail(
                            "updates.cache",
                            "updates",
                            "Update cache",
                            "update-check.json is a symlink or non-regular file.",
                        );
                        c.remediation = "Remove the unsafe symlink manually.";
                        break :blk c;
                    }
                    const c = CheckResult.warning(
                        "updates.cache",
                        "updates",
                        "Update cache",
                        std.fmt.allocPrint(alloc(), "Could not read update cache: {s}", .{le.message}) catch "Could not read update cache.",
                    );
                    break :blk c;
                }
                break :blk CheckResult.warning(
                    "updates.cache",
                    "updates",
                    "Update cache",
                    "Could not read update cache.",
                );
            };
            if (raw == null) {
                break :blk CheckResult.pass(
                    "updates.cache",
                    "updates",
                    "Update cache",
                    "No update cache yet.",
                );
            }
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc(), raw.?, .{}) catch {
                var c = CheckResult.warning(
                    "updates.cache",
                    "updates",
                    "Update cache",
                    "Update cache contains invalid JSON.",
                );
                c.remediation = "Run `aid doctor --fix` or `aid cache clean --update`.";
                c.putRepair(repair.CLEAR_CORRUPT_UPDATE_CACHE);
                break :blk c;
            };
            switch (parsed) {
                .object => |obj| {
                    const checked = obj.get("checked_at_ms") orelse {
                        var c = CheckResult.warning("updates.cache", "updates", "Update cache", "Update cache contains invalid JSON.");
                        c.remediation = "Run `aid doctor --fix` or `aid cache clean --update`.";
                        c.putRepair(repair.CLEAR_CORRUPT_UPDATE_CACHE);
                        break :blk c;
                    };
                    if (checked != .integer) {
                        var c = CheckResult.warning("updates.cache", "updates", "Update cache", "Update cache contains invalid JSON.");
                        c.remediation = "Run `aid doctor --fix` or `aid cache clean --update`.";
                        c.putRepair(repair.CLEAR_CORRUPT_UPDATE_CACHE);
                        break :blk c;
                    }
                    var latest: ?[]const u8 = null;
                    if (obj.get("latest")) |l| {
                        if (l == .string) latest = l.string;
                    }
                    const checked_at = util.formatIso8601(checked.integer);
                    cached = UpdateCache{ .checked_at_ms = checked.integer, .latest = latest };
                    var c = CheckResult.pass(
                        "updates.cache",
                        "updates",
                        "Update cache",
                        std.fmt.allocPrint(alloc(), "Valid cache (last checked {s}).", .{checked_at}) catch "Valid update cache.",
                    );
                    c.putEvidence("checked_at", .{ .string = checked_at });
                    c.putEvidence("latest", .{ .string = latest orelse "(none)" });
                    break :blk c;
                },
                else => {
                    var c = CheckResult.warning("updates.cache", "updates", "Update cache", "Update cache contains invalid JSON.");
                    c.remediation = "Run `aid doctor --fix` or `aid cache clean --update`.";
                    c.putRepair(repair.CLEAR_CORRUPT_UPDATE_CACHE);
                    break :blk c;
                },
            }
        };
        results.append(cache_check) catch {};
    } else {
        results.append(CheckResult.skipped(
            "updates.cache",
            "updates",
            "Update cache",
            "Skipped because configuration directory is unavailable.",
        )) catch {};
    }

    const current = doctor.VERSION;
    if (ctx.offline) {
        results.append(CheckResult.skipped(
            "updates.availability",
            "updates",
            "CLI version currency",
            std.fmt.allocPrint(alloc(), "Skipped in offline mode (current: {s}).", .{current}) catch "Skipped in offline mode.",
        )) catch {};
        return results;
    }
    if (ctx.env("AIDC_NO_UPDATE_CHECK") != null) {
        results.append(CheckResult.skipped(
            "updates.availability",
            "updates",
            "CLI version currency",
            std.fmt.allocPrint(alloc(), "Disabled via AIDC_NO_UPDATE_CHECK (current: {s}).", .{current}) catch "Update check disabled.",
        )) catch {};
        return results;
    }

    // Reuse a fresh cached lookup; never write to the cache during doctor.
    var latest_tag: ?[]const u8 = null;
    if (!shouldCheck(cached, util.nowMs())) {
        latest_tag = if (cached) |c| c.latest else null;
    } else {
        const url = blk: {
            if (ctx.env("AIDC_UPDATE_URL")) |raw| {
                if (config_mod.isPermittedDownloadUrl(raw)) break :blk raw;
            }
            break :blk DEFAULT_RELEASE_URL;
        };
        latest_tag = fetchLatestTag(url);
    }

    const avail_check = blk: {
        if (latest_tag) |tag| {
            const trimmed = std.mem.trim(u8, tag, " \t\r\n");
            const clean = if (trimmed.len > 0 and trimmed[0] == 'v') trimmed[1..] else trimmed;
            if (isNewer(clean, current)) {
                var c = CheckResult.warning(
                    "updates.availability",
                    "updates",
                    "CLI version currency",
                    std.fmt.allocPrint(alloc(), "Update available: {s} -> {s}.", .{ current, clean }) catch "Update available.",
                );
                c.putEvidence("current", .{ .string = current });
                c.putEvidence("latest", .{ .string = clean });
                c.remediation = "Run `aid upgrade` to update.";
                break :blk c;
            }
            var c = CheckResult.pass(
                "updates.availability",
                "updates",
                "CLI version currency",
                std.fmt.allocPrint(alloc(), "Up to date ({s}).", .{current}) catch "Up to date.",
            );
            c.putEvidence("current", .{ .string = current });
            c.putEvidence("latest", .{ .string = clean });
            break :blk c;
        }
        var c = CheckResult.warning(
            "updates.availability",
            "updates",
            "CLI version currency",
            std.fmt.allocPrint(alloc(), "Could not check latest release (current: {s}).", .{current}) catch "Could not check latest release.",
        );
        c.putEvidence("current", .{ .string = current });
        break :blk c;
    };
    results.append(avail_check) catch {};
    return results;
}

fn fetchLatestTag(url: []const u8) ?[]const u8 {
    const probe = ffi.apiProbeFetch(url);
    if (!probe.ok()) return null;
    const status = probeStatus(probe) orelse return null;
    if (status < 200 or status >= 300) return null;
    if (probeValue(probe, "body_json")) |body| {
        if (body == .object) {
            if (body.object.get("tag_name")) |tag| {
                if (tag == .string) return tag.string;
            }
        }
    }
    return null;
}

test "update version parsing and comparison" {
    try std.testing.expectEqual([3]u64{ 2, 0, 2 }, parseVersion("v2.0.2").?);
    try std.testing.expect(parseVersion("2.0.2-rc.1") == null);
    const pre = parseVersionWithPrerelease("2.1.0-rc.1").?;
    try std.testing.expectEqual(@as(u64, 1), pre[3]);
    try std.testing.expect(isNewer("2.0.2", "2.1.0-rc.1"));
    try std.testing.expect(!isNewer("2.1.0", "2.1.0"));
    try std.testing.expect(shouldCheck(null, 0));
    try std.testing.expect(!shouldCheck(UpdateCache{ .checked_at_ms = 1000, .latest = null }, 2000));
    try std.testing.expect(shouldCheck(UpdateCache{ .checked_at_ms = 1000, .latest = null }, 1000 + CHECK_INTERVAL_MS));
}
