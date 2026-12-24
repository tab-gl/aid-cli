//! err.zig — structured error type with human-friendly guidance, codes, docs.
//! Faithful port of rust/crates/aid-core/src/error.rs (via the frozen Blood
//! reference). Every AidError preserves the exact user-visible message.

const std = @import("std");
const main_mod = @import("main.zig");

pub const DOCS_TROUBLESHOOTING_URL = "https://docs.ace-base.cc/cli/troubleshooting";

pub const ErrorKind = enum {
    general,
    invalid_file_type,
    invalid_json,
    invalid_token_data,
    session_invalid,
    session_expired,
    auth_required,
    lock_timeout,
    network_timeout,
    network_error,
    config_invalid,
    project_not_linked,
    sdk_error,
    upgrade_error,
    checksum_mismatch,
    usage,
    unknown_command,
    not_found,
    cancelled,
};

pub const ErrorDetails = struct {
    code: []const u8,
    title: []const u8,
    message: []const u8,
    suggestion: ?[]const u8,
    hint_command: ?[]const u8,
    doc_url: []const u8,
};

pub const AidError = struct {
    message: []const u8,
    kind: ErrorKind = .general,
    silent: bool = false,
    code: ?[]const u8 = null,
    suggestion: ?[]const u8 = null,
    hint_command: ?[]const u8 = null,
    doc_slug: ?[]const u8 = null,
};

pub fn newError(message: []const u8) AidError {
    return .{ .message = message };
}

pub fn withKind(kind: ErrorKind, message: []const u8) AidError {
    var e = newError(message);
    e.kind = kind;
    return e;
}

pub fn withCode(e: AidError, code: []const u8) AidError {
    var m = e;
    m.code = code;
    return m;
}

pub fn withSuggestion(e: AidError, suggestion: []const u8) AidError {
    var m = e;
    m.suggestion = suggestion;
    return m;
}

pub fn withHint(e: AidError, command: []const u8) AidError {
    var m = e;
    m.hint_command = command;
    return m;
}

pub fn silentError() AidError {
    var e = newError("");
    e.silent = true;
    return e;
}

pub fn isSilent(e: AidError) bool {
    return e.silent;
}

const InferResult = struct {
    code: []const u8,
    title: []const u8,
    suggestion: ?[]const u8,
    hint_command: ?[]const u8,
    slug: []const u8,
};

/// Resolve a stable error code/title/suggestion/hint/doc anchor using explicit
/// fields first, pattern inference second.
pub fn details(e: AidError) ErrorDetails {
    const lower = std.ascii.allocLowerString(main_mod.a(), e.message) catch e.message;
    const inferred = infer(e.kind, lower);
    return .{
        .code = e.code orelse inferred.code,
        .title = inferred.title,
        .message = e.message,
        .suggestion = e.suggestion orelse inferred.suggestion,
        .hint_command = e.hint_command orelse inferred.hint_command,
        .doc_url = std.fmt.allocPrint(main_mod.a(), "{s}#{s}", .{ DOCS_TROUBLESHOOTING_URL, e.doc_slug orelse inferred.slug }) catch DOCS_TROUBLESHOOTING_URL,
    };
}

fn tuple(code: []const u8, title: []const u8, suggestion: ?[]const u8, hint: ?[]const u8, slug: []const u8) InferResult {
    return .{ .code = code, .title = title, .suggestion = suggestion, .hint_command = hint, .slug = slug };
}

fn infer(kind: ErrorKind, lower: []const u8) InferResult {
    return switch (kind) {
        .auth_required => tuple("AUTH_NOT_SIGNED_IN", "Authentication required", "Run `aid login` to sign in with your Ace ID account.", "aid doctor --check auth", "authentication"),
        .session_expired, .session_invalid => tuple("AUTH_SESSION_EXPIRED", "Authentication failed", "Run `aid login` to create a fresh session.", "aid doctor --check auth", "authentication"),
        .invalid_token_data => tuple("AUTH_TOKEN_CORRUPT", "Invalid session file", "Run `aid logout && aid login` to recreate your local session.", "aid doctor --check auth", "authentication"),
        .invalid_file_type => tuple("FS_INVALID_FILE_TYPE", "Unsafe file type", "Replace the symlink or special file with a regular private file.", "aid doctor --check filesystem", "filesystem"),
        .invalid_json => tuple("CFG_INVALID_JSON", "Malformed JSON file", "Inspect the JSON file for syntax errors or run `aid config validate`.", "aid doctor --check configuration,project", "configuration"),
        .lock_timeout => tuple("AUTH_LOCK_TIMEOUT", "Session lock busy", "Wait for the other `aid` command to finish, then retry.", "aid doctor --check auth", "authentication"),
        .network_timeout => tuple("NET_TIMEOUT", "Request timed out", "Check network/proxy connectivity or raise `AIDC_REQUEST_TIMEOUT_MS`.", "aid network diagnose", "network"),
        .network_error => tuple("NET_REQUEST_FAILED", "Network request failed", "Verify connectivity, DNS, TLS, and proxy settings.", "aid network diagnose", "network"),
        .config_invalid => tuple("CFG_INVALID", "Invalid configuration", "Review your `AIDC_*` variables or active profile settings.", "aid config validate", "configuration"),
        .project_not_linked => tuple("PRJ_NOT_LINKED", "Project not linked", "Run `aid setup` or `aid link <app_id>` inside your project folder.", "aid doctor --check project", "project"),
        .sdk_error => tuple("SDK_ERROR", "SDK operation failed", "Check `aid sdk status` or run `aid sdk repair`.", "aid doctor --check sdk", "sdk"),
        .checksum_mismatch => tuple("UPG_CHECKSUM_MISMATCH", "Checksum verification failed", "Retry the download or inspect `SHA256SUMS` before installing.", "aid upgrade --check", "rollback"),
        .upgrade_error => tuple("UPG_FAILED", "Upgrade failed", "Run `aid upgrade --rollback` to restore a backup if one exists.", "aid doctor --check installation", "rollback"),
        .unknown_command => tuple("CLI_UNKNOWN_COMMAND", "Unknown command", "Run `aid --help`, `aid search <keyword>`, or `aid menu`.", null, "commands"),
        .usage => tuple("CLI_USAGE", "Invalid arguments", "Pass `--help` to inspect usage and supported flags.", null, "commands"),
        .not_found => tuple("RES_NOT_FOUND", "Resource not found", "Double-check the identifier or list available items.", null, "general"),
        .cancelled => tuple("CLI_CANCELLED", "Operation cancelled", null, null, "general"),
        .general => inferGeneral(lower),
    };
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

fn inferGeneral(lower: []const u8) InferResult {
    if (contains(lower, "not signed in")) {
        return tuple("AUTH_NOT_SIGNED_IN", "Authentication required", "Run `aid login` to sign in with your Ace ID account.", "aid doctor --check auth", "authentication");
    } else if (contains(lower, "session is no longer valid") or contains(lower, "session has expired") or contains(lower, "another issuer")) {
        return tuple("AUTH_SESSION_EXPIRED", "Authentication failed", "Run `aid login` to sign in against the active issuer.", "aid doctor --check auth", "authentication");
    } else if (contains(lower, "timed out")) {
        return tuple("NET_TIMEOUT", "Request timed out", "Check connectivity or increase `AIDC_REQUEST_TIMEOUT_MS`.", "aid network diagnose", "network");
    } else if (contains(lower, "network request failed")) {
        return tuple("NET_REQUEST_FAILED", "Network request failed", "Verify DNS, TLS, and proxy configuration.", "aid network diagnose", "network");
    } else if (contains(lower, "checksum mismatch")) {
        return tuple("UPG_CHECKSUM_MISMATCH", "Checksum verification failed", "Abort and retry from the official GitHub release.", "aid upgrade --check", "rollback");
    } else if (contains(lower, "unknown command:")) {
        return tuple("CLI_UNKNOWN_COMMAND", "Unknown command", "Run `aid --help` or `aid search <keyword>`.", null, "commands");
    } else if (contains(lower, "usage:") or contains(lower, "unknown flag")) {
        return tuple("CLI_USAGE", "Invalid arguments", null, null, "commands");
    } else if (contains(lower, "aidc_") or contains(lower, "unknown profile")) {
        return tuple("CFG_INVALID", "Invalid configuration", "Run `aid config validate` to inspect invalid settings.", "aid config validate", "configuration");
    } else {
        return tuple("GENERAL_ERROR", "Command failed", null, null, "general");
    }
}

/// JSON payload for `AIDC_ERROR_FORMAT=json` (schema identical to the Rust
/// error.rs `details_to_json`).
pub fn detailsJson(d: ErrorDetails) std.json.Value {
    const alloc = main_mod.a();
    var err_obj = std.json.ObjectMap.init(alloc);
    err_obj.put("code", .{ .string = d.code }) catch return .null;
    err_obj.put("title", .{ .string = d.title }) catch return .null;
    err_obj.put("message", .{ .string = d.message }) catch return .null;
    err_obj.put("suggestion", if (d.suggestion) |s| std.json.Value{ .string = s } else .null) catch return .null;
    err_obj.put("hint_command", if (d.hint_command) |s| std.json.Value{ .string = s } else .null) catch return .null;
    err_obj.put("doc_url", .{ .string = d.doc_url }) catch return .null;
    var root = std.json.ObjectMap.init(alloc);
    root.put("schema_version", .{ .integer = 1 }) catch return .null;
    root.put("error", std.json.Value{ .object = err_obj }) catch return .null;
    return std.json.Value{ .object = root };
}

/// Result alias used across the shell: command functions return
/// `Err(AidError)!void`-style via Zig errors carrying a payload through
/// `dispatch.fail(err)`. The most recent failure is stored here because Zig
/// error unions cannot carry payloads.
pub var last_error: ?AidError = null;

pub fn fail(e: AidError) error{AidFailure} {
    last_error = e;
    return error.AidFailure;
}

pub fn failMsg(message: []const u8) error{AidFailure} {
    return fail(newError(message));
}
