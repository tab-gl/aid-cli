//! config/profiles.zig — named configuration profiles with isolated token
//! storage. Faithful port of rust/crates/aid-core/src/config/profiles.rs.

const std = @import("std");
const main_mod = @import("../main.zig");
const errmod = @import("../err.zig");
const storage = @import("storage.zig");
const paths = @import("paths.zig");
const util = @import("../util.zig");

const alloc = main_mod.a;

pub const PROFILES_FILE = "profiles.json";
pub const PROFILE_ENV = "AIDC_PROFILE";
pub const DEFAULT_PROFILE_NAME = "default";

/// Process-wide profile override supplied by `--profile`.
var override_profile: ?[]const u8 = null;

pub const ProfileSettings = struct {
    issuer: ?[]const u8 = null,
    client_id: ?[]const u8 = null,
    callback_port: ?i64 = null,
    scopes: ?[]const u8 = null,
    request_timeout_ms: ?i64 = null,
    callback_timeout_ms: ?i64 = null,
    refresh_leeway_ms: ?i64 = null,
    channel: ?[]const u8 = null,
};

pub const ProfileStore = struct {
    active: ?[]const u8 = null,
    profiles: std.StringArrayHashMap(ProfileSettings),
};

pub fn defaultStore() ProfileStore {
    return .{ .active = null, .profiles = std.StringArrayHashMap(ProfileSettings).init(alloc()) };
}

pub fn defaultSettings() ProfileSettings {
    return .{};
}

/// Set the process-wide profile override supplied by `--profile`.
pub fn setOverride(name: ?[]const u8) void {
    const trimmed = if (name) |n| std.mem.trim(u8, n, " \t") else null;
    override_profile = if (trimmed != null and trimmed.?.len != 0) trimmed else null;
}

/// Return the explicit CLI/env profile selection (`--profile` > `AIDC_PROFILE`).
pub fn explicitSelection() ?[]const u8 {
    if (override_profile) |name| return name;
    if (std.process.getEnvVarOwned(alloc(), PROFILE_ENV)) |v| {
        const trimmed = std.mem.trim(u8, v, " \t");
        if (trimmed.len != 0) return trimmed;
    } else |_| {}
    return null;
}

/// Validate a named profile identifier (safe for path segments; disallows
/// `default`). Port of profiles::validate_name with identical messages.
pub fn validateName(name: []const u8) error{AidFailure}!void {
    const trimmed = std.mem.trim(u8, name, " \t");
    if (trimmed.len == 0) {
        errmod.last_error = errmod.withKind(.config_invalid, "Profile name cannot be empty.");
        return error.AidFailure;
    }
    if (std.ascii.eqlIgnoreCase(trimmed, DEFAULT_PROFILE_NAME)) {
        errmod.last_error = errmod.withKind(.config_invalid, "The name `default` is reserved for the built-in default profile.");
        return error.AidFailure;
    }
    if (trimmed.len > 64 or std.mem.eql(u8, trimmed, ".") or std.mem.eql(u8, trimmed, "..")) {
        errmod.last_error = errmod.withKind(.config_invalid, std.fmt.allocPrint(alloc(), "Invalid profile name `{s}`.", .{name}) catch "Invalid profile name.");
        return error.AidFailure;
    }
    var ok = true;
    for (trimmed, 0..) |ch, idx| {
        const alnum = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9');
        if (idx == 0) {
            if (!alnum) ok = false;
        } else if (!alnum and ch != '.' and ch != '_' and ch != '-') {
            ok = false;
        }
    }
    if (std.mem.indexOf(u8, trimmed, "..") != null) ok = false;
    if (!ok) {
        errmod.last_error = errmod.withKind(.config_invalid, std.fmt.allocPrint(alloc(), "Invalid profile name `{s}`. Use 1-64 ASCII letters, digits, '.', '_' or '-', starting with a letter or digit.", .{name}) catch "Invalid profile name.");
        return error.AidFailure;
    }
}

pub fn storePath(config_dir: []const u8) []const u8 {
    return std.fmt.allocPrint(alloc(), "{s}/{s}", .{ config_dir, PROFILES_FILE }) catch "";
}

pub fn profileDir(config_dir: []const u8, name: []const u8) []const u8 {
    return std.fmt.allocPrint(alloc(), "{s}/profiles/{s}", .{ config_dir, name }) catch "";
}

pub fn tokensFileFor(config_dir: []const u8, profile: ?[]const u8) []const u8 {
    if (profile) |name| {
        if (name.len != 0 and !std.mem.eql(u8, name, DEFAULT_PROFILE_NAME)) {
            return std.fmt.allocPrint(alloc(), "{s}/tokens.json", .{profileDir(config_dir, name)}) catch "";
        }
    }
    return std.fmt.allocPrint(alloc(), "{s}/tokens.json", .{config_dir}) catch "";
}

// ---- JSON mapping ----------------------------------------------------------

fn optString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return v.string;
    }
    return null;
}

fn optInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    if (obj.get(key)) |v| {
        if (v == .integer) return v.integer;
    }
    return null;
}

fn settingsToJson(s: ProfileSettings) std.json.Value {
    var obj = std.json.ObjectMap.init(alloc());
    if (s.issuer) |v| obj.put("issuer", .{ .string = v }) catch {};
    if (s.client_id) |v| obj.put("client_id", .{ .string = v }) catch {};
    if (s.callback_port) |v| obj.put("callback_port", .{ .integer = v }) catch {};
    if (s.scopes) |v| obj.put("scopes", .{ .string = v }) catch {};
    if (s.request_timeout_ms) |v| obj.put("request_timeout_ms", .{ .integer = v }) catch {};
    if (s.callback_timeout_ms) |v| obj.put("callback_timeout_ms", .{ .integer = v }) catch {};
    if (s.refresh_leeway_ms) |v| obj.put("refresh_leeway_ms", .{ .integer = v }) catch {};
    if (s.channel) |v| obj.put("channel", .{ .string = v }) catch {};
    return std.json.Value{ .object = obj };
}

fn settingsFromJson(v: std.json.Value) ProfileSettings {
    switch (v) {
        .object => |obj| {
            return .{
                .issuer = optString(obj, "issuer"),
                .client_id = optString(obj, "client_id"),
                .callback_port = optInt(obj, "callback_port"),
                .scopes = optString(obj, "scopes"),
                .request_timeout_ms = optInt(obj, "request_timeout_ms"),
                .callback_timeout_ms = optInt(obj, "callback_timeout_ms"),
                .refresh_leeway_ms = optInt(obj, "refresh_leeway_ms"),
                .channel = optString(obj, "channel"),
            };
        },
        else => return defaultSettings(),
    }
}

fn storeToJson(store: ProfileStore) std.json.Value {
    var obj = std.json.ObjectMap.init(alloc());
    if (store.active) |name| obj.put("active", .{ .string = name }) catch {};
    var profiles_obj = std.json.ObjectMap.init(alloc());
    var it = store.profiles.iterator();
    while (it.next()) |entry| {
        profiles_obj.put(entry.key_ptr.*, settingsToJson(entry.value_ptr.*)) catch {};
    }
    obj.put("profiles", std.json.Value{ .object = profiles_obj }) catch {};
    return std.json.Value{ .object = obj };
}

fn storeFromJson(raw: []const u8) error{AidFailure}!ProfileStore {
    const value = std.json.parseFromSliceLeaky(std.json.Value, alloc(), raw, .{}) catch {
        errmod.last_error = errmod.withKind(.invalid_json, std.fmt.allocPrint(alloc(), "{s} contains invalid JSON.", .{PROFILES_FILE}) catch "profiles.json contains invalid JSON.");
        return error.AidFailure;
    };
    var store = defaultStore();
    switch (value) {
        .object => |obj| {
            store.active = optString(obj, "active");
            if (obj.get("profiles")) |p| {
                if (p == .object) {
                    // BTreeMap ordering: sort profile names.
                    var names = std.ArrayList([]const u8).init(alloc());
                    var it = p.object.iterator();
                    while (it.next()) |entry| names.append(entry.key_ptr.*) catch {};
                    std.mem.sort([]const u8, names.items, {}, struct {
                        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                            return std.mem.order(u8, a, b) == .lt;
                        }
                    }.lessThan);
                    for (names.items) |name| {
                        store.profiles.put(name, settingsFromJson(p.object.get(name).?)) catch {};
                    }
                }
            }
        },
        else => {},
    }
    return store;
}

// ---- load/save -------------------------------------------------------------

pub fn loadFrom(config_dir: []const u8) error{AidFailure}!ProfileStore {
    const path = storePath(config_dir);
    const raw = try storage.readToStringChecked(path);
    if (raw == null) return defaultStore();
    return storeFromJson(raw.?);
}

pub fn load() error{AidFailure}!ProfileStore {
    const dir = try paths.configDir();
    return loadFrom(dir);
}

pub fn saveTo(config_dir: []const u8, store: ProfileStore) error{AidFailure}!void {
    try storage.writeJsonAtomic(storePath(config_dir), storeToJson(store), true, storage.PRIVATE_FILE_MODE);
}

pub fn save(store: ProfileStore) error{AidFailure}!void {
    const dir = try paths.configDir();
    try saveTo(dir, store);
}

fn lookupProfile(store: ProfileStore, name: []const u8) ?ProfileSettings {
    return store.profiles.get(name);
}

/// Resolve the active named profile and its settings.
pub fn resolveActive() error{AidFailure}!struct { name: ?[]const u8, settings: ProfileSettings } {
    const dir = try paths.configDir();
    return resolveActiveIn(dir);
}

pub fn resolveActiveIn(config_dir: []const u8) error{AidFailure}!struct { name: ?[]const u8, settings: ProfileSettings } {
    const explicit = explicitSelection();
    const store = try loadFrom(config_dir);

    if (explicit) |name| {
        if (std.ascii.eqlIgnoreCase(name, DEFAULT_PROFILE_NAME)) {
            return .{ .name = null, .settings = defaultSettings() };
        }
        try validateName(name);
        if (lookupProfile(store, name)) |settings| {
            return .{ .name = name, .settings = settings };
        }
        errmod.last_error = errmod.withKind(.config_invalid, std.fmt.allocPrint(alloc(), "Unknown profile `{s}`. Create it with `aid config profile create {s}` or list profiles with `aid config profile list`.", .{ name, name }) catch "Unknown profile.");
        return error.AidFailure;
    }

    if (store.active) |active| {
        if (lookupProfile(store, active)) |settings| {
            return .{ .name = active, .settings = settings };
        }
    }

    return .{ .name = null, .settings = defaultSettings() };
}

/// Active named profile for display/diagnostics; null for the default profile.
pub fn activeNameBestEffort(config_dir: []const u8) ?[]const u8 {
    if (explicitSelection()) |explicit| {
        if (std.ascii.eqlIgnoreCase(explicit, DEFAULT_PROFILE_NAME)) return null;
        validateName(explicit) catch return null;
        return explicit;
    }
    const store = loadFrom(config_dir) catch return null;
    const active = store.active orelse return null;
    if (lookupProfile(store, active) != null) {
        validateName(active) catch return null;
        return active;
    }
    return null;
}

test "validates profile names" {
    if (validateName("staging")) |_| {} else |_| try std.testing.expect(false);
    if (validateName("prod-us_1.a")) |_| {} else |_| try std.testing.expect(false);
    try std.testing.expectError(error.AidFailure, validateName(""));
    try std.testing.expectError(error.AidFailure, validateName("default"));
    try std.testing.expectError(error.AidFailure, validateName("../escape"));
    try std.testing.expectError(error.AidFailure, validateName("a/b"));
    try std.testing.expectError(error.AidFailure, validateName("-leading"));
    try std.testing.expectError(error.AidFailure, validateName("a..b"));
}

test "isolates tokens per profile" {
    try std.testing.expectEqualStrings("/cfg/aidc/tokens.json", tokensFileFor("/cfg/aidc", null));
    try std.testing.expectEqualStrings("/cfg/aidc/tokens.json", tokensFileFor("/cfg/aidc", "default"));
    try std.testing.expectEqualStrings("/cfg/aidc/profiles/staging/tokens.json", tokensFileFor("/cfg/aidc", "staging"));
}
