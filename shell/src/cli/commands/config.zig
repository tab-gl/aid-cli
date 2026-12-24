//! cli/commands/config.zig — inspect, validate, and locate CLI configuration
//! without exposing secrets. Port of rust/crates/aid-cli/src/cli/commands/config.rs.

const std = @import("std");
const main_mod = @import("../../main.zig");
const term = @import("../../term.zig");
const errmod = @import("../../err.zig");
const args_mod = @import("../args.zig");
const paths = @import("../../config/paths.zig");
const profiles = @import("../../config/profiles.zig");
const project_config = @import("../../config/project_config.zig");
const config_mod = @import("../../config/config.zig");
const util = @import("../../util.zig");

const alloc = main_mod.a;

const USAGE = "Usage: aid config <show|validate|path|profile> [options]";

pub fn run(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    if (argv.len == 0) {
        printHelp();
        return errmod.failMsg(USAGE);
    }
    const first = argv[0];
    if (std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "help")) {
        printHelp();
        return;
    }
    const rest = argv[1..];
    if (std.mem.eql(u8, first, "show")) return runShow(rest);
    if (std.mem.eql(u8, first, "validate")) return runValidate(rest);
    if (std.mem.eql(u8, first, "path")) return runPath(rest);
    if (std.mem.eql(u8, first, "profile") or std.mem.eql(u8, first, "profiles")) return runProfile(rest);
    return errmod.failMsg(std.fmt.allocPrint(alloc(), "Unknown config subcommand: {s}\n{s}", .{ first, USAGE }) catch USAGE);
}

fn printHelp() void {
    term.println(USAGE);
    term.println("");
    term.println("SUBCOMMANDS");
    term.println("  show [--json]                               Show effective config, sources, and paths (redacted)");
    term.println("  validate [--json]                           Validate env vars, profiles.json, proxies, .aid.json");
    term.println("  path [--json]                               Print configuration directory and key file paths");
    term.println("  profile <list|create|use|delete|current|show>");
    term.println("                                              Manage named configuration profiles and token isolation");
}

/// Shared `--json` flag parse: null means "printed usage, stop".
fn parseJsonFlag(argv: []const []const u8, usage: []const u8) error{AidFailure}!?bool {
    var as_json = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println(usage);
            return null;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else {
            errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Unknown flag: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        }
    }
    return as_json;
}

fn envSource(key: []const u8) []const u8 {
    const v = std.process.getEnvVarOwned(alloc(), key) catch return "default";
    if (std.mem.trim(u8, v, " \t").len == 0) return "default";
    return "env";
}

fn envRaw(key: []const u8) ?[]const u8 {
    return std.process.getEnvVarOwned(alloc(), key) catch null;
}

fn redactedEnvUrl(key: []const u8) ?[]const u8 {
    const raw = envRaw(key) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return null;
    return util.redactUrlCredentials(trimmed) orelse "[REDACTED_INVALID_URL]";
}

const ResolvedPaths = struct { dir: []const u8, tokens: []const u8, cache: []const u8 };

fn resolvePaths() error{AidFailure}!ResolvedPaths {
    const dir = try paths.configDir();
    const active = profiles.activeNameBestEffort(dir);
    return .{
        .dir = dir,
        .tokens = profiles.tokensFileFor(dir, active),
        .cache = try paths.updateCacheFile(),
    };
}

/// Pad to `width` codepoints (Rust's `{:<22}` semantics on a plain label).
fn padChars(label: []const u8, width: usize) []const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < label.len) {
        const n = std.unicode.utf8ByteSequenceLength(label[i]) catch 1;
        i += n;
        count += 1;
    }
    if (count >= width) return label;
    const padding: []const u8 = blk: {
        if (width - count == 0) break :blk "";
        const buf = alloc().alloc(u8, width - count) catch return label;
        @memset(buf, ' ');
        break :blk buf;
    };
    return std.fmt.allocPrint(alloc(), "{s}{s}", .{ label, padding }) catch label;
}

fn runShow(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const as_json = (try parseJsonFlag(argv, "Usage: aid config show [--json]")) orelse return;
    const config = try config_mod.fromEnv();
    const resolved = try resolvePaths();

    var values = std.json.ObjectMap.init(alloc());
    try values.put("issuer", .{ .string = config.issuer });
    try values.put("client_id", .{ .string = config.client_id });
    try values.put("callback_port", .{ .integer = config.callback_port });
    try values.put("redirect_uri", .{ .string = config.redirect_uri });
    try values.put("scopes", .{ .string = config.scopes });
    try values.put("request_timeout_ms", .{ .integer = config.request_timeout_ms });
    try values.put("callback_timeout_ms", .{ .integer = config.callback_timeout_ms });
    try values.put("refresh_leeway_ms", .{ .integer = config.refresh_leeway_ms });
    try values.put("update_check_disabled", .{ .bool = envRaw(config_mod.DISABLE_ENV) != null });
    if (redactedEnvUrl("HTTPS_PROXY") orelse redactedEnvUrl("https_proxy")) |proxy| {
        try values.put("https_proxy", .{ .string = proxy });
    }
    if (redactedEnvUrl("HTTP_PROXY") orelse redactedEnvUrl("http_proxy")) |proxy| {
        try values.put("http_proxy", .{ .string = proxy });
    }
    if (envRaw("NO_PROXY") orelse envRaw("no_proxy")) |np| {
        if (std.mem.trim(u8, np, " \t").len != 0) {
            try values.put("no_proxy", .{ .string = np });
        }
    }

    var sources = std.json.ObjectMap.init(alloc());
    try sources.put("issuer", .{ .string = envSource("AIDC_ISSUER") });
    try sources.put("client_id", .{ .string = envSource("AIDC_CLIENT_ID") });
    try sources.put("callback_port", .{ .string = envSource("AIDC_PORT") });
    try sources.put("scopes", .{ .string = envSource("AIDC_SCOPES") });
    try sources.put("request_timeout_ms", .{ .string = envSource("AIDC_REQUEST_TIMEOUT_MS") });
    try sources.put("callback_timeout_ms", .{ .string = envSource("AIDC_CALLBACK_TIMEOUT_MS") });
    try sources.put("refresh_leeway_ms", .{ .string = envSource("AIDC_REFRESH_LEEWAY_MS") });
    try sources.put("update_check_disabled", .{ .string = if (envRaw(config_mod.DISABLE_ENV) != null) "env" else "default" });

    var paths_obj = std.json.ObjectMap.init(alloc());
    try paths_obj.put("config_dir", .{ .string = resolved.dir });
    try paths_obj.put("tokens_file", .{ .string = resolved.tokens });
    try paths_obj.put("update_cache", .{ .string = resolved.cache });

    const dir = paths.configDir() catch null;
    const active_profile = if (dir) |d| (profiles.activeNameBestEffort(d) orelse profiles.DEFAULT_PROFILE_NAME) else profiles.DEFAULT_PROFILE_NAME;

    if (as_json) {
        var root = std.json.ObjectMap.init(alloc());
        try root.put("schema_version", .{ .integer = 1 });
        try root.put("profile", .{ .string = active_profile });
        try root.put("values", std.json.Value{ .object = values });
        try root.put("sources", std.json.Value{ .object = sources });
        try root.put("paths", std.json.Value{ .object = paths_obj });
        return term.jsonOutput(std.json.Value{ .object = root });
    }

    term.println(term.bold("Ace ID CLI Configuration"));
    term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("profile:"), 22), active_profile }) catch "");
    var it = values.iterator();
    while (it.next()) |entry| {
        var src: []const u8 = "env";
        if (sources.get(entry.key_ptr.*)) |v| {
            if (v == .string) src = v.string;
        }
        const rendered: []const u8 = switch (entry.value_ptr.*) {
            .string => |s| s,
            else => term.jsonCompact(entry.value_ptr.*),
        };
        const label = std.fmt.allocPrint(alloc(), "{s}:", .{entry.key_ptr.*}) catch entry.key_ptr.*;
        const source_tag = std.fmt.allocPrint(alloc(), "({s})", .{src}) catch "";
        const line = std.fmt.allocPrint(alloc(), "  {s} {s} {s}", .{ padChars(term.dim(label), 22), rendered, term.dim(source_tag) }) catch "";
        term.println(line);
    }
    term.println("");
    term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("config_dir:"), 22), resolved.dir }) catch "");
    term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("tokens_file:"), 22), resolved.tokens }) catch "");
    term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("update_cache:"), 22), resolved.cache }) catch "");
}

fn runValidate(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const as_json = (try parseJsonFlag(argv, "Usage: aid config validate [--json]")) orelse return;
    var errors = std.json.Array.init(alloc());
    var warnings = std.json.Array.init(alloc());

    const checks = [_]struct { key: []const u8, message: []const u8 }{
        .{ .key = "AIDC_ISSUER", .message = "AIDC_ISSUER must be a valid HTTPS URL (or loopback HTTP) without credentials, query, or fragment." },
        .{ .key = "AIDC_PORT", .message = "AIDC_PORT must be an integer between 1 and 65535." },
        .{ .key = "AIDC_REQUEST_TIMEOUT_MS", .message = "AIDC_REQUEST_TIMEOUT_MS must be a positive integer." },
        .{ .key = "AIDC_CALLBACK_TIMEOUT_MS", .message = "AIDC_CALLBACK_TIMEOUT_MS must be a positive integer." },
        .{ .key = "AIDC_REFRESH_LEEWAY_MS", .message = "AIDC_REFRESH_LEEWAY_MS must be a positive integer." },
    };
    for (checks) |check| {
        const value = envRaw(check.key) orelse continue;
        if (value.len == 0) continue;
        // Validate exactly this variable, with defaults for everything else.
        const ok = blk: {
            const single = struct {
                var key_buf: []const u8 = "";
                var value_buf: []const u8 = "";
                fn probe(key: []const u8) ?[]const u8 {
                    if (std.mem.eql(u8, key, key_buf)) return value_buf;
                    return null;
                }
            };
            single.key_buf = check.key;
            single.value_buf = value;
            if (config_mod.fromLookup(single.probe)) |_| {
                break :blk true;
            } else |_| {
                break :blk false;
            }
        };
        if (!ok) {
            var obj = std.json.ObjectMap.init(alloc());
            try obj.put("key", .{ .string = check.key });
            try obj.put("message", .{ .string = check.message });
            try errors.append(std.json.Value{ .object = obj });
        }
    }

    if (envRaw(config_mod.SDK_INSTALL_TIMEOUT_ENV)) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len != 0) {
            const parsed = std.fmt.parseInt(u64, trimmed, 10) catch 0;
            if (parsed == 0) {
                var obj = std.json.ObjectMap.init(alloc());
                try obj.put("key", .{ .string = config_mod.SDK_INSTALL_TIMEOUT_ENV });
                try obj.put("message", .{ .string = "AIDC_SDK_INSTALL_TIMEOUT_MS must be a positive integer." });
                try errors.append(std.json.Value{ .object = obj });
            }
        }
    }

    for ([_][]const u8{ config_mod.SDK_RELEASE_BASE_ENV, config_mod.UPDATE_URL_ENV }) |url_key| {
        if (envRaw(url_key)) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t");
            if (trimmed.len != 0 and !config_mod.isPermittedDownloadUrl(trimmed)) {
                var obj = std.json.ObjectMap.init(alloc());
                try obj.put("key", .{ .string = url_key });
                try obj.put("message", .{ .string = std.fmt.allocPrint(alloc(), "{s} must be an HTTPS or 127.0.0.1 HTTP URL without credentials.", .{url_key}) catch "Invalid URL." });
                try errors.append(std.json.Value{ .object = obj });
            }
        }
    }

    for ([_][]const u8{ "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy" }) |proxy_key| {
        if (envRaw(proxy_key)) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t");
            if (trimmed.len != 0) {
                if (config_mod.parseUrl(trimmed)) |url| {
                    if (!config_mod.isSupportedProxyUrl(trimmed)) {
                        var obj = std.json.ObjectMap.init(alloc());
                        try obj.put("key", .{ .string = proxy_key });
                        try obj.put("message", .{ .string = std.fmt.allocPrint(alloc(), "{s} uses an unsupported proxy scheme.", .{proxy_key}) catch "Unsupported proxy scheme." });
                        try errors.append(std.json.Value{ .object = obj });
                    }
                    _ = url;
                } else {
                    var obj = std.json.ObjectMap.init(alloc());
                    try obj.put("key", .{ .string = proxy_key });
                    try obj.put("message", .{ .string = std.fmt.allocPrint(alloc(), "{s} is not a valid URL.", .{proxy_key}) catch "Invalid proxy URL." });
                    try errors.append(std.json.Value{ .object = obj });
                }
            }
        }
    }

    if (paths.configDir()) |dir| {
        _ = profiles.loadFrom(dir) catch {
            const message = if (errmod.last_error) |le| le.message else "unreadable";
            var obj = std.json.ObjectMap.init(alloc());
            try obj.put("key", .{ .string = profiles.PROFILES_FILE });
            try obj.put("message", .{ .string = message });
            try errors.append(std.json.Value{ .object = obj });
        };
    } else |e| {
        const message = if (errmod.last_error) |le| le.message else @errorName(e);
        var obj = std.json.ObjectMap.init(alloc());
        try obj.put("key", .{ .string = "config_dir" });
        try obj.put("message", .{ .string = message });
        try errors.append(std.json.Value{ .object = obj });
    }

    var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (std.process.getCwd(&cwd_buffer)) |cwd| {
        const cwd_dup = alloc().dupe(u8, cwd) catch cwd;
        const project_file = paths.join(cwd_dup, project_config.CONFIG_FILE);
        if (project_config.read(project_file, project_config.CONFIG_FILE)) |maybe_doc| {
            if (maybe_doc) |doc| {
                if (project_config.strField(doc, "app_id") == null) {
                    var obj = std.json.ObjectMap.init(alloc());
                    try obj.put("key", .{ .string = ".aid.json" });
                    try obj.put("message", .{ .string = ".aid.json is missing a valid app_id." });
                    try warnings.append(std.json.Value{ .object = obj });
                }
            }
        } else |_| {
            const message = if (errmod.last_error) |le| le.message else "unreadable";
            var obj = std.json.ObjectMap.init(alloc());
            try obj.put("key", .{ .string = ".aid.json" });
            try obj.put("message", .{ .string = message });
            try errors.append(std.json.Value{ .object = obj });
        }
    } else |_| {}

    const valid = errors.items.len == 0;
    if (as_json) {
        var root = std.json.ObjectMap.init(alloc());
        try root.put("schema_version", .{ .integer = 1 });
        try root.put("valid", .{ .bool = valid });
        try root.put("errors", std.json.Value{ .array = errors });
        try root.put("warnings", std.json.Value{ .array = warnings });
        return term.jsonOutput(std.json.Value{ .object = root });
    } else if (valid) {
        term.success("Configuration is valid.");
        for (warnings.items) |item| {
            term.warn(std.fmt.allocPrint(alloc(), "{s}: {s}", .{ strField(item, "key"), strField(item, "message") }) catch "");
        }
    } else {
        for (errors.items) |item| {
            term.failure(std.fmt.allocPrint(alloc(), "{s}: {s}", .{ strField(item, "key"), strField(item, "message") }) catch "");
        }
        for (warnings.items) |item| {
            term.warn(std.fmt.allocPrint(alloc(), "{s}: {s}", .{ strField(item, "key"), strField(item, "message") }) catch "");
        }
    }

    if (!valid) {
        errmod.last_error = errmod.silentError();
        return error.AidFailure;
    }
}

fn strField(value: std.json.Value, key: []const u8) []const u8 {
    switch (value) {
        .object => |obj| {
            if (obj.get(key)) |v| {
                if (v == .string) return v.string;
            }
        },
        else => {},
    }
    return "";
}

fn runPath(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const as_json = (try parseJsonFlag(argv, "Usage: aid config path [--json]")) orelse return;
    const resolved = try resolvePaths();
    if (as_json) {
        var root = std.json.ObjectMap.init(alloc());
        try root.put("schema_version", .{ .integer = 1 });
        try root.put("config_dir", .{ .string = resolved.dir });
        try root.put("tokens_file", .{ .string = resolved.tokens });
        try root.put("update_cache", .{ .string = resolved.cache });
        return term.jsonOutput(std.json.Value{ .object = root });
    }
    term.println(resolved.dir);
}

fn runProfile(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid config profile <list|create|use|delete|current|show> [options]";
    if (argv.len == 0) {
        term.println(usage);
        errmod.last_error = errmod.withKind(.usage, usage);
        return error.AidFailure;
    }
    const sub = argv[0];
    if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "help")) {
        term.println(usage);
        term.println("");
        term.println("SUBCOMMANDS");
        term.println("  list [--json]                   List saved profiles and highlight the active one");
        term.println("  current [--json]                Print the active profile name (default if unset)");
        term.println("  show [<name>] [--json]          Show settings and isolated token path for a profile");
        term.println("  create <name> [--issuer <url>] [--client-id <id>] [--port <n>] [--scopes <s>] [--use] [--json]");
        term.println("                                  Create or update a named profile");
        term.println("  use <name|default> [--json]     Switch the active profile (use `default` to reset)");
        term.println("  delete <name> [--purge-tokens] [--json]");
        term.println("                                  Delete a named profile (optionally delete its token file)");
        return;
    }
    const rest = argv[1..];
    if (std.mem.eql(u8, sub, "list") or std.mem.eql(u8, sub, "ls")) return profileList(rest);
    if (std.mem.eql(u8, sub, "current")) return profileCurrent(rest);
    if (std.mem.eql(u8, sub, "show")) return profileShow(rest);
    if (std.mem.eql(u8, sub, "create") or std.mem.eql(u8, sub, "set")) return profileCreate(rest);
    if (std.mem.eql(u8, sub, "use") or std.mem.eql(u8, sub, "switch")) return profileUse(rest);
    if (std.mem.eql(u8, sub, "delete") or std.mem.eql(u8, sub, "rm")) return profileDelete(rest);
    errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unknown profile subcommand: {s}\n{s}", .{ sub, usage }) catch usage);
    return error.AidFailure;
}

fn profileList(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const as_json = (try parseJsonFlag(argv, "Usage: aid config profile list [--json]")) orelse return;
    const dir = try paths.configDir();
    const store = try profiles.loadFrom(dir);
    const active = profiles.activeNameBestEffort(dir) orelse profiles.DEFAULT_PROFILE_NAME;

    var items = std.json.Array.init(alloc());
    var rows = std.ArrayList([]const []const u8).init(alloc());
    const default_tokens = profiles.tokensFileFor(dir, null);

    {
        var obj = std.json.ObjectMap.init(alloc());
        try obj.put("name", .{ .string = profiles.DEFAULT_PROFILE_NAME });
        try obj.put("active", .{ .bool = std.mem.eql(u8, active, profiles.DEFAULT_PROFILE_NAME) });
        try obj.put("issuer", .null);
        try obj.put("tokens_file", .{ .string = default_tokens });
        try items.append(std.json.Value{ .object = obj });
        try rows.append(&.{
            if (std.mem.eql(u8, active, profiles.DEFAULT_PROFILE_NAME)) "* default" else "default",
            "(default / env)",
            default_tokens,
        });
    }
    var it = store.profiles.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const settings = entry.value_ptr.*;
        const is_active = std.mem.eql(u8, active, name);
        const tokens_path = profiles.tokensFileFor(dir, name);
        var obj = std.json.ObjectMap.init(alloc());
        try obj.put("name", .{ .string = name });
        try obj.put("active", .{ .bool = is_active });
        try obj.put("issuer", if (settings.issuer) |i| std.json.Value{ .string = i } else .null);
        try obj.put("client_id", if (settings.client_id) |c| std.json.Value{ .string = c } else .null);
        try obj.put("callback_port", if (settings.callback_port) |p| std.json.Value{ .integer = p } else .null);
        try obj.put("tokens_file", .{ .string = tokens_path });
        try items.append(std.json.Value{ .object = obj });
        try rows.append(&.{
            if (is_active) std.fmt.allocPrint(alloc(), "* {s}", .{name}) catch name else name,
            settings.issuer orelse "(inherit default)",
            tokens_path,
        });
    }
    if (as_json) {
        var root = std.json.ObjectMap.init(alloc());
        try root.put("schema_version", .{ .integer = 1 });
        try root.put("active", .{ .string = active });
        try root.put("profiles", std.json.Value{ .array = items });
        return term.jsonOutput(std.json.Value{ .object = root });
    }
    term.table(&.{ "PROFILE", "ISSUER", "TOKENS FILE" }, rows.items);
}

fn profileCurrent(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const as_json = (try parseJsonFlag(argv, "Usage: aid config profile current [--json]")) orelse return;
    const dir = try paths.configDir();
    const active = profiles.activeNameBestEffort(dir) orelse profiles.DEFAULT_PROFILE_NAME;
    const tokens_file = profiles.tokensFileFor(dir, if (std.mem.eql(u8, active, profiles.DEFAULT_PROFILE_NAME)) null else active);
    if (as_json) {
        var root = std.json.ObjectMap.init(alloc());
        try root.put("schema_version", .{ .integer = 1 });
        try root.put("profile", .{ .string = active });
        try root.put("tokens_file", .{ .string = tokens_file });
        return term.jsonOutput(std.json.Value{ .object = root });
    }
    term.println(active);
}

fn profileShow(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid config profile show [<name>] [--json]";
    var name: ?[]const u8 = null;
    var as_json = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println(usage);
            return;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unknown flag: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        } else if (name == null) {
            name = arg;
        } else {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unexpected argument: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        }
    }
    const dir = try paths.configDir();
    const store = try profiles.loadFrom(dir);
    const target = name orelse (profiles.activeNameBestEffort(dir) orelse profiles.DEFAULT_PROFILE_NAME);
    const is_default = std.mem.eql(u8, target, profiles.DEFAULT_PROFILE_NAME);
    const settings = if (is_default) profiles.defaultSettings() else (store.profiles.get(target) orelse {
        errmod.last_error = errmod.withKind(.not_found, std.fmt.allocPrint(alloc(), "Profile `{s}` does not exist.", .{target}) catch "Profile does not exist.");
        return error.AidFailure;
    });
    const tokens_file = profiles.tokensFileFor(dir, if (is_default) null else target);
    if (as_json) {
        var settings_obj = std.json.ObjectMap.init(alloc());
        try settings_obj.put("issuer", if (settings.issuer) |v| std.json.Value{ .string = v } else .null);
        try settings_obj.put("client_id", if (settings.client_id) |v| std.json.Value{ .string = v } else .null);
        try settings_obj.put("callback_port", if (settings.callback_port) |v| std.json.Value{ .integer = v } else .null);
        try settings_obj.put("scopes", if (settings.scopes) |v| std.json.Value{ .string = v } else .null);
        try settings_obj.put("request_timeout_ms", if (settings.request_timeout_ms) |v| std.json.Value{ .integer = v } else .null);
        try settings_obj.put("callback_timeout_ms", if (settings.callback_timeout_ms) |v| std.json.Value{ .integer = v } else .null);
        try settings_obj.put("refresh_leeway_ms", if (settings.refresh_leeway_ms) |v| std.json.Value{ .integer = v } else .null);
        try settings_obj.put("channel", if (settings.channel) |v| std.json.Value{ .string = v } else .null);
        var root = std.json.ObjectMap.init(alloc());
        try root.put("schema_version", .{ .integer = 1 });
        try root.put("name", .{ .string = target });
        try root.put("settings", std.json.Value{ .object = settings_obj });
        try root.put("tokens_file", .{ .string = tokens_file });
        return term.jsonOutput(std.json.Value{ .object = root });
    }
    term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Profile:"), 18), term.bold(target) }) catch "");
    if (settings.issuer) |v| term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Issuer:"), 18), v }) catch "");
    if (settings.client_id) |v| term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Client ID:"), 18), v }) catch "");
    if (settings.callback_port) |v| term.println(std.fmt.allocPrint(alloc(), "  {s} {d}", .{ padChars(term.dim("Callback port:"), 18), v }) catch "");
    if (settings.scopes) |v| term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Scopes:"), 18), v }) catch "");
    term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Tokens file:"), 18), tokens_file }) catch "");
}

fn profileCreate(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid config profile create <name> [--issuer <url>] [--client-id <id>] [--port <n>] [--scopes <s>] [--use] [--json]";
    var name: ?[]const u8 = null;
    var settings = profiles.defaultSettings();
    var activate = false;
    var as_json = false;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println(usage);
            return;
        } else if (std.mem.eql(u8, arg, "--use")) {
            activate = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (std.mem.eql(u8, arg, "--issuer")) {
            if (i + 1 >= argv.len) {
                errmod.last_error = errmod.withKind(.usage, "--issuer requires a value.");
                return error.AidFailure;
            }
            i += 1;
            settings.issuer = try config_mod.normalizeIssuer(argv[i]);
        } else if (std.mem.eql(u8, arg, "--client-id")) {
            if (i + 1 >= argv.len) {
                errmod.last_error = errmod.withKind(.usage, "--client-id requires a value.");
                return error.AidFailure;
            }
            i += 1;
            const trimmed = std.mem.trim(u8, argv[i], " \t");
            if (trimmed.len == 0) {
                errmod.last_error = errmod.withKind(.config_invalid, "--client-id must not be empty.");
                return error.AidFailure;
            }
            settings.client_id = trimmed;
        } else if (std.mem.eql(u8, arg, "--port")) {
            if (i + 1 >= argv.len) {
                errmod.last_error = errmod.withKind(.usage, "--port requires a value.");
                return error.AidFailure;
            }
            i += 1;
            settings.callback_port = try config_mod.parsePort(argv[i]);
        } else if (std.mem.eql(u8, arg, "--scopes")) {
            if (i + 1 >= argv.len) {
                errmod.last_error = errmod.withKind(.usage, "--scopes requires a value.");
                return error.AidFailure;
            }
            i += 1;
            settings.scopes = std.mem.trim(u8, argv[i], " \t");
        } else if (std.mem.startsWith(u8, arg, "-")) {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unknown flag: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        } else if (name == null) {
            name = arg;
        } else {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unexpected argument: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        }
    }
    const target = name orelse {
        errmod.last_error = errmod.withKind(.usage, usage);
        return error.AidFailure;
    };
    try profiles.validateName(target);
    const dir = try paths.configDir();
    var store = try profiles.loadFrom(dir);
    store.profiles.put(target, settings) catch @panic("out of memory");
    if (activate) store.active = target;
    try profiles.saveTo(dir, store);
    const tokens_file = profiles.tokensFileFor(dir, target);
    if (as_json) {
        var settings_obj = std.json.ObjectMap.init(alloc());
        try settings_obj.put("issuer", if (settings.issuer) |v| std.json.Value{ .string = v } else .null);
        try settings_obj.put("client_id", if (settings.client_id) |v| std.json.Value{ .string = v } else .null);
        try settings_obj.put("callback_port", if (settings.callback_port) |v| std.json.Value{ .integer = v } else .null);
        try settings_obj.put("scopes", if (settings.scopes) |v| std.json.Value{ .string = v } else .null);
        try settings_obj.put("request_timeout_ms", if (settings.request_timeout_ms) |v| std.json.Value{ .integer = v } else .null);
        try settings_obj.put("callback_timeout_ms", if (settings.callback_timeout_ms) |v| std.json.Value{ .integer = v } else .null);
        try settings_obj.put("refresh_leeway_ms", if (settings.refresh_leeway_ms) |v| std.json.Value{ .integer = v } else .null);
        try settings_obj.put("channel", if (settings.channel) |v| std.json.Value{ .string = v } else .null);
        var root = std.json.ObjectMap.init(alloc());
        try root.put("schema_version", .{ .integer = 1 });
        try root.put("name", .{ .string = target });
        try root.put("active", .{ .bool = store.active != null and std.mem.eql(u8, store.active.?, target) });
        try root.put("settings", std.json.Value{ .object = settings_obj });
        try root.put("tokens_file", .{ .string = tokens_file });
        return term.jsonOutput(std.json.Value{ .object = root });
    }
    term.success(std.fmt.allocPrint(alloc(), "Saved profile `{s}` (tokens isolated at {s}).", .{ target, tokens_file }) catch "");
    if (activate) {
        term.info(std.fmt.allocPrint(alloc(), "Switched active profile to `{s}`.", .{target}) catch "");
    }
}

fn profileUse(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid config profile use <name|default> [--json]";
    var name: ?[]const u8 = null;
    var as_json = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println(usage);
            return;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unknown flag: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        } else if (name == null) {
            name = arg;
        } else {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unexpected argument: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        }
    }
    const target = name orelse {
        errmod.last_error = errmod.withKind(.usage, usage);
        return error.AidFailure;
    };
    const dir = try paths.configDir();
    var store = try profiles.loadFrom(dir);
    var active_tokens_profile: ?[]const u8 = null;
    if (std.mem.eql(u8, target, profiles.DEFAULT_PROFILE_NAME)) {
        store.active = null;
    } else {
        try profiles.validateName(target);
        if (store.profiles.get(target) == null) {
            errmod.last_error = errmod.withKind(.not_found, std.fmt.allocPrint(alloc(), "Profile `{s}` does not exist. Create it with `aid config profile create {s}`.", .{ target, target }) catch "Profile does not exist.");
            return error.AidFailure;
        }
        store.active = target;
        active_tokens_profile = target;
    }
    try profiles.saveTo(dir, store);
    const tokens_file = profiles.tokensFileFor(dir, active_tokens_profile);
    const display = active_tokens_profile orelse profiles.DEFAULT_PROFILE_NAME;
    if (as_json) {
        var root = std.json.ObjectMap.init(alloc());
        try root.put("schema_version", .{ .integer = 1 });
        try root.put("active", .{ .string = display });
        try root.put("tokens_file", .{ .string = tokens_file });
        return term.jsonOutput(std.json.Value{ .object = root });
    }
    term.success(std.fmt.allocPrint(alloc(), "Active profile set to `{s}` (tokens: {s}).", .{ display, tokens_file }) catch "");
}

fn profileDelete(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid config profile delete <name> [--purge-tokens] [--json]";
    var name: ?[]const u8 = null;
    var purge = false;
    var as_json = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println(usage);
            return;
        } else if (std.mem.eql(u8, arg, "--purge-tokens")) {
            purge = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unknown flag: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        } else if (name == null) {
            name = arg;
        } else {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unexpected argument: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        }
    }
    const target = name orelse {
        errmod.last_error = errmod.withKind(.usage, usage);
        return error.AidFailure;
    };
    if (std.mem.eql(u8, target, profiles.DEFAULT_PROFILE_NAME)) {
        errmod.last_error = errmod.withKind(.config_invalid, "The built-in `default` profile cannot be deleted.");
        return error.AidFailure;
    }
    try profiles.validateName(target);
    const dir = try paths.configDir();
    var store = try profiles.loadFrom(dir);
    const removed = store.profiles.orderedRemove(target);
    if (!removed) {
        errmod.last_error = errmod.withKind(.not_found, std.fmt.allocPrint(alloc(), "Profile `{s}` does not exist.", .{target}) catch "Profile does not exist.");
        return error.AidFailure;
    }
    if (store.active != null and std.mem.eql(u8, store.active.?, target)) {
        store.active = null;
    }
    try profiles.saveTo(dir, store);
    var tokens_removed = false;
    if (purge) {
        const profile_dir = paths.join(paths.join(paths.join(dir, "profiles"), target), "");
        const profile_dir_trimmed = profile_dir[0 .. profile_dir.len - 1];
        if (std.fs.cwd().statFile(profile_dir_trimmed)) |meta| {
            if (meta.kind == .directory) {
                std.fs.cwd().deleteTree(profile_dir_trimmed) catch {};
                tokens_removed = true;
            }
        } else |_| {}
    }
    if (as_json) {
        var root = std.json.ObjectMap.init(alloc());
        try root.put("schema_version", .{ .integer = 1 });
        try root.put("deleted", .{ .string = target });
        try root.put("tokens_removed", .{ .bool = tokens_removed });
        return term.jsonOutput(std.json.Value{ .object = root });
    }
    term.success(std.fmt.allocPrint(alloc(), "Deleted profile `{s}`.", .{target}) catch "");
}
