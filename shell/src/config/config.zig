//! config/config.zig — runtime configuration resolved from env + profile.
//! Faithful port of rust/crates/aid-core/src/config/mod.rs, including
//! validation messages. URL checks reproduce the url crate semantics the CLI
//! relies on (scheme/host/userinfo/query/fragment).

const std = @import("std");
const main_mod = @import("../main.zig");
const errmod = @import("../err.zig");
const paths = @import("paths.zig");
const profiles = @import("profiles.zig");
const util = @import("../util.zig");

const alloc = main_mod.a;

pub const DEFAULT_ISSUER = "https://identity.ace-base.cc";
pub const DEFAULT_CLIENT_ID = "aidc-cli";
pub const DEFAULT_CALLBACK_PORT: i64 = 7357;
pub const DEFAULT_SCOPES = "openid profile email offline_access";
pub const DEFAULT_CALLBACK_TIMEOUT_MS: i64 = 5 * 60 * 1000;
pub const DEFAULT_REFRESH_LEEWAY_MS: i64 = 60 * 1000;
pub const DEFAULT_REQUEST_TIMEOUT_MS: i64 = 15 * 1000;

pub const SDK_RELEASE_BASE_ENV = "AIDC_SDK_RELEASE_BASE";
pub const SDK_INSTALL_TIMEOUT_ENV = "AIDC_SDK_INSTALL_TIMEOUT_MS";
pub const DISABLE_ENV = "AIDC_NO_UPDATE_CHECK";
pub const UPDATE_URL_ENV = "AIDC_UPDATE_URL";

pub const Config = struct {
    issuer: []const u8,
    client_id: []const u8,
    callback_port: i64,
    redirect_uri: []const u8,
    scopes: []const u8,
    callback_timeout_ms: i64,
    refresh_leeway_ms: i64,
    request_timeout_ms: i64,

    /// Seconds value used in user-facing timeout messages (v1 formatting).
    pub fn requestTimeoutLabel(self: Config) []const u8 {
        return util.jsSeconds(@intCast(self.request_timeout_ms));
    }

    pub fn callbackTimeoutLabel(self: Config) []const u8 {
        return util.jsSeconds(@intCast(self.callback_timeout_ms));
    }
};

fn lookup(key: []const u8) ?[]const u8 {
    const v = std.process.getEnvVarOwned(alloc(), key) catch return null;
    if (std.mem.trim(u8, v, " \t\r\n").len == 0) return null;
    return v;
}

/// Resolve configuration: env > active profile > defaults.
pub fn fromEnv() error{AidFailure}!Config {
    var profile = profiles.defaultSettings();
    if (paths.configDir()) |dir| {
        const resolved = try profiles.resolveActiveIn(dir);
        profile = resolved.settings;
    } else |e| {
        if (profiles.explicitSelection() != null) return e;
    }
    return fromLookupWithProfile(lookup, profile);
}

pub fn fromLookup(probe: *const fn ([]const u8) ?[]const u8) error{AidFailure}!Config {
    return fromLookupWithProfile(probe, profiles.defaultSettings());
}

fn envOrProfile(probe: *const fn ([]const u8) ?[]const u8, key: []const u8, prof: ?[]const u8) ?[]const u8 {
    if (probe(key)) |v| {
        if (std.mem.trim(u8, v, " \t").len != 0) return v;
    }
    return prof;
}

pub fn fromLookupWithProfile(probe: *const fn ([]const u8) ?[]const u8, profile: profiles.ProfileSettings) error{AidFailure}!Config {
    const issuer = try normalizeIssuer(envOrProfile(probe, "AIDC_ISSUER", profile.issuer) orelse DEFAULT_ISSUER);
    const client_id = blk: {
        const v = envOrProfile(probe, "AIDC_CLIENT_ID", profile.client_id);
        if (v) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t");
            if (trimmed.len != 0) break :blk trimmed;
        }
        break :blk DEFAULT_CLIENT_ID;
    };
    const port_raw = envOrProfile(probe, "AIDC_PORT", if (profile.callback_port) |p| std.fmt.allocPrint(alloc(), "{d}", .{p}) catch null else null);
    const callback_port = try parsePort(port_raw);
    const scopes = try normalizeScopes(envOrProfile(probe, "AIDC_SCOPES", profile.scopes));
    const callback_timeout_ms = try parsePositiveInt(envOrProfile(probe, "AIDC_CALLBACK_TIMEOUT_MS", if (profile.callback_timeout_ms) |ms| std.fmt.allocPrint(alloc(), "{d}", .{ms}) catch null else null), DEFAULT_CALLBACK_TIMEOUT_MS);
    const refresh_leeway_ms = try parsePositiveInt(envOrProfile(probe, "AIDC_REFRESH_LEEWAY_MS", if (profile.refresh_leeway_ms) |ms| std.fmt.allocPrint(alloc(), "{d}", .{ms}) catch null else null), DEFAULT_REFRESH_LEEWAY_MS);
    const request_timeout_ms = try parsePositiveInt(envOrProfile(probe, "AIDC_REQUEST_TIMEOUT_MS", if (profile.request_timeout_ms) |ms| std.fmt.allocPrint(alloc(), "{d}", .{ms}) catch null else null), DEFAULT_REQUEST_TIMEOUT_MS);

    return Config{
        .issuer = issuer,
        .client_id = client_id,
        .callback_port = callback_port,
        .redirect_uri = std.fmt.allocPrint(alloc(), "http://127.0.0.1:{d}/callback", .{callback_port}) catch "http://127.0.0.1:7357/callback",
        .scopes = scopes,
        .callback_timeout_ms = callback_timeout_ms,
        .refresh_leeway_ms = refresh_leeway_ms,
        .request_timeout_ms = request_timeout_ms,
    };
}

/// Minimal URL check matching the url crate behaviours the CLI depends on:
/// absolute scheme://host, optional port, userinfo/query/fragment detection.
pub const ParsedUrl = struct {
    scheme: []const u8,
    host: []const u8,
    has_userinfo: bool,
    has_query: bool,
    has_fragment: bool,
    port: ?u16,
};

pub fn parseUrl(raw: []const u8) ?ParsedUrl {
    if (raw.len == 0) return null;
    const scheme_end = std.mem.indexOf(u8, raw, "://") orelse return null;
    if (scheme_end == 0) return null;
    const scheme = raw[0..scheme_end];
    for (scheme) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '-' and ch != '.') return null;
    }
    if (!std.ascii.isAlphabetic(scheme[0])) return null;
    const rest = raw[scheme_end + 3 ..];
    // Split authority from path/query/fragment.
    var authority_end = rest.len;
    for (rest, 0..) |ch, i| {
        if (ch == '/' or ch == '?' or ch == '#') {
            authority_end = i;
            break;
        }
    }
    const authority = rest[0..authority_end];
    const after = rest[authority_end..];
    if (authority.len == 0) return null;

    var host_part = authority;
    var has_userinfo = false;
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        has_userinfo = true;
        host_part = authority[at + 1 ..];
    }
    var host = host_part;
    var port: ?u16 = null;
    if (std.mem.lastIndexOfScalar(u8, host_part, ':')) |colon| {
        // Do not treat the colons inside an IPv6 bracket as a port separator.
        if (std.mem.indexOfScalar(u8, host_part, ']')) |bracket| {
            if (colon > bracket) {
                host = host_part[0..colon];
                port = std.fmt.parseInt(u16, host_part[colon + 1 ..], 10) catch return null;
            }
        } else if (std.mem.indexOfScalar(u8, host_part, ':') == colon) {
            host = host_part[0..colon];
            port = std.fmt.parseInt(u16, host_part[colon + 1 ..], 10) catch return null;
        }
    }
    if (host.len == 0) return null;
    return .{
        .scheme = scheme,
        .host = host,
        .has_userinfo = has_userinfo,
        .has_query = std.mem.indexOfScalar(u8, after, '?') != null,
        .has_fragment = std.mem.indexOfScalar(u8, after, '#') != null,
        .port = port,
    };
}

fn isLocalHost(host: []const u8) bool {
    return std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "[::1]") or std.mem.eql(u8, host, "::1");
}

/// Port of config::normalize_issuer with identical messages.
pub fn normalizeIssuer(value: []const u8) error{AidFailure}![]const u8 {
    const url = parseUrl(value) orelse {
        return errmod.failMsg("AIDC_ISSUER must be a valid absolute URL.");
    };
    const local = isLocalHost(url.host);
    if (!std.mem.eql(u8, url.scheme, "https") and !(std.mem.eql(u8, url.scheme, "http") and local)) {
        return errmod.failMsg("AIDC_ISSUER must use HTTPS unless it targets localhost.");
    }
    if (url.has_userinfo) {
        return errmod.failMsg("AIDC_ISSUER must not include credentials, query parameters, or a fragment.");
    }
    if (url.has_query or url.has_fragment) {
        return errmod.failMsg("AIDC_ISSUER must not include credentials, query parameters, or a fragment.");
    }
    return std.mem.trimRight(u8, value, "/");
}

/// Port of config::parse_port with identical message.
pub fn parsePort(value: ?[]const u8) error{AidFailure}!i64 {
    const raw = value orelse return DEFAULT_CALLBACK_PORT;
    if (raw.len == 0) return DEFAULT_CALLBACK_PORT;
    const trimmed = std.mem.trim(u8, raw, " \t");
    const parsed = std.fmt.parseInt(i64, trimmed, 10) catch {
        return errmod.failMsg("AIDC_PORT must be an integer between 1 and 65535.");
    };
    if (parsed < 1 or parsed > 65535) {
        return errmod.failMsg("AIDC_PORT must be an integer between 1 and 65535.");
    }
    return parsed;
}

fn parsePositiveInt(value: ?[]const u8, fallback: i64) error{AidFailure}!i64 {
    const raw = value orelse return fallback;
    if (raw.len == 0) return fallback;
    const trimmed = std.mem.trim(u8, raw, " \t");
    const parsed = std.fmt.parseInt(u64, trimmed, 10) catch {
        return errmod.failMsg("Timeout and refresh-leeway environment values must be positive integers.");
    };
    if (parsed == 0 or parsed > @as(u64, @intCast(std.math.maxInt(i64)))) {
        return errmod.failMsg("Timeout and refresh-leeway environment values must be positive integers.");
    }
    return @intCast(parsed);
}

fn normalizeScopes(value: ?[]const u8) error{AidFailure}![]const u8 {
    var scopes: []const u8 = DEFAULT_SCOPES;
    if (value) |v| {
        const trimmed = std.mem.trim(u8, v, " \t");
        if (trimmed.len != 0) scopes = trimmed;
    }
    if (scopes.len == 0) {
        return errmod.failMsg("AIDC_SCOPES must contain a space-separated list of scopes.");
    }
    return scopes;
}

/// Port of http::is_permitted_download_url.
pub fn isPermittedDownloadUrl(raw: []const u8) bool {
    const url = parseUrl(raw) orelse return false;
    if (url.has_userinfo) return false;
    if (std.mem.eql(u8, url.scheme, "https")) return true;
    if (std.mem.eql(u8, url.scheme, "http")) return std.mem.eql(u8, url.host, "127.0.0.1");
    return false;
}

/// True when the proxy URL parses as http/https/socks5/socks5h (config validate).
pub fn isSupportedProxyUrl(raw: []const u8) bool {
    const url = parseUrl(raw) orelse return false;
    return std.mem.eql(u8, url.scheme, "http") or std.mem.eql(u8, url.scheme, "https") or
        std.mem.eql(u8, url.scheme, "socks5") or std.mem.eql(u8, url.scheme, "socks5h");
}

// ---- tests -----------------------------------------------------------------

test "defaults match v1" {
    const c = try fromLookup(&struct {
        fn probe(_: []const u8) ?[]const u8 {
            return null;
        }
    }.probe);
    try std.testing.expectEqualStrings("https://identity.ace-base.cc", c.issuer);
    try std.testing.expectEqualStrings("aidc-cli", c.client_id);
    try std.testing.expectEqual(@as(i64, 7357), c.callback_port);
    try std.testing.expectEqualStrings("http://127.0.0.1:7357/callback", c.redirect_uri);
    try std.testing.expectEqualStrings("openid profile email offline_access", c.scopes);
    try std.testing.expectEqual(@as(i64, 15000), c.request_timeout_ms);
    try std.testing.expectEqual(@as(i64, 60000), c.refresh_leeway_ms);
}

test "issuer requires https except loopback" {
    const probe = struct {
        var value: ?[]const u8 = null;
        fn p(k: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, k, "AIDC_ISSUER")) return value;
            return null;
        }
    };
    probe.value = "http://example.com";
    try std.testing.expectError(error.AidFailure, fromLookup(probe.p));
    probe.value = "http://127.0.0.1:8080";
    _ = try fromLookup(probe.p);
    probe.value = "http://localhost:8080";
    _ = try fromLookup(probe.p);
    probe.value = "not a url";
    try std.testing.expectError(error.AidFailure, fromLookup(probe.p));
    probe.value = null;
}

test "issuer rejects credentials, query and fragment" {
    const probe = struct {
        var value: ?[]const u8 = null;
        fn p(k: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, k, "AIDC_ISSUER")) return value;
            return null;
        }
    };
    probe.value = "https://user:pw@example.com";
    try std.testing.expectError(error.AidFailure, fromLookup(probe.p));
    probe.value = "https://example.com?x=1";
    try std.testing.expectError(error.AidFailure, fromLookup(probe.p));
    probe.value = "https://example.com#frag";
    try std.testing.expectError(error.AidFailure, fromLookup(probe.p));
    probe.value = null;
}

test "issuer trailing slashes stripped, base path kept" {
    const issuer = try normalizeIssuer("https://example.com/base///");
    try std.testing.expectEqualStrings("https://example.com/base", issuer);
}

test "port must be in range" {
    try std.testing.expectError(error.AidFailure, parsePort("0"));
    try std.testing.expectError(error.AidFailure, parsePort("70000"));
    try std.testing.expectError(error.AidFailure, parsePort("abc"));
    try std.testing.expectEqual(@as(i64, 9000), try parsePort("9000"));
}

test "timeouts must be positive integers" {
    try std.testing.expectError(error.AidFailure, parsePositiveInt("0", 10));
    try std.testing.expectError(error.AidFailure, parsePositiveInt("-5", 10));
    try std.testing.expectError(error.AidFailure, parsePositiveInt("1.5", 10));
    try std.testing.expectEqual(@as(i64, 2500), try parsePositiveInt("2500", 10));
}

test "permitted download urls" {
    try std.testing.expect(isPermittedDownloadUrl("https://example.com/x.aar"));
    try std.testing.expect(isPermittedDownloadUrl("http://127.0.0.1/x"));
    try std.testing.expect(!isPermittedDownloadUrl("http://example.com/x"));
    try std.testing.expect(!isPermittedDownloadUrl("https://user@example.com/x"));
    try std.testing.expect(!isPermittedDownloadUrl("ftp://example.com/x"));
    try std.testing.expect(!isPermittedDownloadUrl("not a url"));
}
