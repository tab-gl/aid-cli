//! cli/commands/api_commands.zig — TLS-bound commands that run through the
//! Rust core (`aid_api_call`/`aid_me`) over the C ABI: whoami, test-auth,
//! apps, clients. Ports of rust/crates/aid-cli/src/cli/commands/{whoami,
//! test_auth,apps,clients}.rs plus the shared api/client.rs semantics
//! (api_json / api_fetch messages, encode_segment, list_options).

const std = @import("std");
const main_mod = @import("../../main.zig");
const term = @import("../../term.zig");
const errmod = @import("../../err.zig");
const args_mod = @import("../args.zig");
const ffi = @import("../../ffi.zig");
const config_mod = @import("../../config/config.zig");

const alloc = main_mod.a;

// ---- shared JSON helpers (cli/commands/mod.rs) ------------------------------

/// Treat an empty argument as absent, the way v1's truthiness checks do.
pub fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    if (v.len == 0) return null;
    return v;
}

/// Accept exactly `["--json"]` (or nothing) for commands that only support it.
pub fn jsonOnly(args: []const []const u8, usage: []const u8) error{AidFailure}!bool {
    if (args.len == 0) return false;
    if (args.len == 1 and std.mem.eql(u8, args[0], "--json")) return true;
    return errmod.failMsg(usage);
}

/// Convert a JSON value to the text v1 printed with `String(value)`.
pub fn valueText(value: ?std.json.Value) ?[]const u8 {
    const v = value orelse return null;
    switch (v) {
        .null => return null,
        .string => |s| return s,
        else => return term.jsonCompact(v),
    }
}

/// Table cell rendering: missing values become an em dash.
pub fn cell(value: ?std.json.Value) []const u8 {
    return valueText(value) orelse "—";
}

/// First non-empty string among `keys` (v1's `name || email || sub`).
pub fn firstString(object: std.json.ObjectMap, keys: []const []const u8) ?[]const u8 {
    for (keys) |key| {
        if (object.get(key)) |v| {
            if (v == .string and v.string.len != 0) return v.string;
        }
    }
    return null;
}

fn isObject(value: std.json.Value) bool {
    return value == .object;
}

pub fn expectObject(value: std.json.Value, message: []const u8) error{AidFailure, OutOfMemory}!void {
    if (!isObject(value)) return errmod.failMsg(message);
}

pub fn expectObjectArray(value: std.json.Value, message: []const u8) error{AidFailure, OutOfMemory}!void {
    if (value != .array) return errmod.failMsg(message);
    for (value.array.items) |item| {
        if (!isObject(item)) return errmod.failMsg(message);
    }
}

pub fn stringList(value: ?std.json.Value) []const []const u8 {
    var out = std.ArrayList([]const u8).init(alloc());
    const v = value orelse return out.items;
    switch (v) {
        .array => |items| {
            for (items.items) |item| {
                if (item == .string) out.append(item.string) catch {};
            }
        },
        else => {},
    }
    return out.items;
}

/// Percent-encode a path segment (matches encodeURIComponent for identifiers).
pub fn encodeSegment(value: []const u8) []const u8 {
    var out = std.ArrayList(u8).init(alloc());
    for (value) |byte| {
        const ch: u8 = byte;
        const ok = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or
            ch == '!' or ch == '~' or ch == '*' or ch == '\'' or ch == '(' or ch == ')';
        if (ok) {
            out.append(ch) catch {};
        } else {
            out.writer().print("%{X:0>2}", .{byte}) catch {};
        }
    }
    return out.items;
}

// ---- api client semantics (api/client.rs) -----------------------------------

const ApiEnvelope = struct {
    status: u16,
    body_json: ?std.json.Value,
    body_text: ?[]const u8,
    error_detail: ?[]const u8,
};

fn envelopeFromApi(result: ffi.CallResult) error{AidFailure}!ApiEnvelope {
    if (!result.ok()) {
        return errmod.fail(errmod.withKind(.general, ffi.errorMessage(result.json)));
    }
    const obj = result.json.object;
    const status: u16 = blk: {
        if (obj.get("status")) |s| {
            if (s == .integer) break :blk @intCast(s.integer);
        }
        break :blk 0;
    };
    const body_json: ?std.json.Value = if (obj.get("body_json")) |v|
        (if (v == .null) null else v)
    else
        null;
    const body_text: ?[]const u8 = if (obj.get("body_text")) |v|
        (if (v == .null) null else v.string)
    else
        null;
    const error_detail: ?[]const u8 = if (obj.get("error_detail")) |v|
        (if (v == .null) null else v.string)
    else
        null;
    return .{ .status = status, .body_json = body_json, .body_text = body_text, .error_detail = error_detail };
}

fn isSuccessStatus(status: u16) bool {
    return status >= 200 and status < 300;
}

/// Port of api_json(): decode a JSON response, mapping non-2xx to the exact
/// error text.
fn apiJson(method: []const u8, path: []const u8, body: ?[]const u8) error{AidFailure}!std.json.Value {
    const envelope = try envelopeFromApi(ffi.apiCall(method, path, body));
    if (!isSuccessStatus(envelope.status)) {
        return errmod.failMsg(std.fmt.allocPrint(alloc(), "Request failed ({d}): {s}", .{
            envelope.status,
            envelope.error_detail orelse "",
        }) catch "Request failed.");
    }
    if (envelope.body_json) |value| return value;
    return errmod.failMsg(std.fmt.allocPrint(alloc(), "Request succeeded but returned invalid JSON (HTTP {d}).", .{envelope.status}) catch "Invalid JSON response.");
}

/// Port of api_get_json(config, path).
fn apiGetJson(path: []const u8) error{AidFailure}!std.json.Value {
    return apiJson("GET", path, null);
}

// ---- list options (cli/commands/list_options.rs) ----------------------------

const ListOptions = struct {
    json: bool,
    search: []const u8,
    limit: ?usize,
};

fn parseListOptions(argv: []const []const u8, usage: []const u8) error{AidFailure}!ListOptions {
    const options = [_]args_mod.Opt{
        args_mod.flag("json", null),
        args_mod.value("search", null),
        args_mod.value("limit", null),
    };
    const parsed = switch (args_mod.parse(argv, &options)) {
        .ok => |p| p,
        .err => return errmod.failMsg(usage),
    };
    if (parsed.positionals.items.len != 0) return errmod.failMsg(usage);

    var limit: ?usize = null;
    if (parsed.getValue("limit")) |raw| {
        var digits_only = raw.len != 0;
        for (raw) |ch| {
            if (!std.ascii.isDigit(ch)) digits_only = false;
        }
        const parsed_limit = std.fmt.parseInt(usize, raw, 10) catch null;
        const valid = if (parsed_limit) |l| l >= 1 else false;
        if (digits_only and valid) {
            limit = parsed_limit;
        } else {
            return errmod.failMsg("--limit must be a positive integer.");
        }
    }
    const search_raw = parsed.getValue("search") orelse "";
    const lowered = alloc().dupe(u8, std.mem.trim(u8, search_raw, " \t")) catch @panic("out of memory");
    for (lowered, 0..) |ch, idx| lowered[idx] = std.ascii.toLower(ch);
    return .{ .json = parsed.getFlag("json"), .search = lowered, .limit = limit };
}

fn filterResources(
    items: []const std.json.Value,
    search: []const u8,
    limit: ?usize,
    searchable: *const fn (std.json.Value) []const []const u8,
) []const std.json.Value {
    const needle = search;
    var filtered = std.ArrayList(std.json.Value).init(alloc());
    if (needle.len == 0) {
        filtered.appendSlice(items) catch {};
    } else {
        for (items) |item| {
            for (searchable(item)) |hay| {
                const hay_lower = alloc().dupe(u8, hay) catch @panic("out of memory");
                for (hay_lower, 0..) |ch, idx| hay_lower[idx] = std.ascii.toLower(ch);
                if (std.mem.indexOf(u8, hay_lower, needle) != null) {
                    filtered.append(item) catch {};
                    break;
                }
            }
        }
    }
    if (limit) |l| {
        const take = @min(l, filtered.items.len);
        return filtered.items[0..take];
    }
    return filtered.items;
}

// ---- whoami -----------------------------------------------------------------

pub fn whoami(args: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const USAGE = "Usage: aid whoami [--json]";
    if (args.len == 1 and (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h"))) {
        term.println(USAGE);
        return;
    }
    const as_json = try jsonOnly(args, USAGE);
    _ = try config_mod.fromEnv();

    const result = ffi.me();
    if (!result.ok()) {
        return errmod.fail(errmod.withKind(.general, ffi.errorMessage(result.json)));
    }
    const user = result.json;
    if (!isObject(user)) {
        return errmod.failMsg("The identity endpoint returned an unexpected account response.");
    }

    const name = firstString(user.object, &.{ "name", "preferred_username", "email", "sub" });
    const email: ?std.json.Value = user.object.get("email");
    const subject: ?std.json.Value = user.object.get("sub");

    if (as_json) {
        var result_obj = std.json.ObjectMap.init(alloc());
        if (name) |n| try result_obj.put("name", .{ .string = n });
        if (email != null and email.? == .string) try result_obj.put("email", email.?);
        if (subject != null and subject.? == .string) try result_obj.put("sub", subject.?);
        return term.jsonOutput(std.json.Value{ .object = result_obj });
    }

    term.fields(&.{
        .{ .label = "Signed in as", .value = name },
        .{ .label = "Email", .value = if (email != null and email.? == .string) email.?.string else null },
        .{ .label = "Subject", .value = if (subject != null and subject.? == .string) subject.?.string else null },
    });
}

// ---- test-auth --------------------------------------------------------------

pub fn testAuth(args: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const USAGE = "Usage: aid test-auth [--json]";
    if (args.len == 1 and (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h"))) {
        term.println(USAGE);
        return;
    }
    const as_json = try jsonOnly(args, USAGE);
    const config = try config_mod.fromEnv();

    const result = ffi.me();
    if (!result.ok()) {
        return errmod.fail(errmod.withKind(.general, ffi.errorMessage(result.json)));
    }
    const user = result.json;
    if (!isObject(user)) {
        return errmod.failMsg("Authentication check failed: the identity endpoint returned an unexpected response.");
    }

    const account_raw = firstString(user.object, &.{ "name", "preferred_username", "email", "sub" }) orelse {
        return errmod.failMsg("Authentication check failed: the identity endpoint did not return a recognizable account.");
    };
    const trimmed = std.mem.trim(u8, account_raw, " \t");
    if (trimmed.len == 0) {
        return errmod.failMsg("Authentication check failed: the identity endpoint did not return a recognizable account.");
    }
    const account = trimmed;
    const subject: ?std.json.Value = user.object.get("sub");

    if (as_json) {
        var result_obj = std.json.ObjectMap.init(alloc());
        try result_obj.put("status", .{ .string = "ok" });
        try result_obj.put("issuer", .{ .string = config.issuer });
        try result_obj.put("client_id", .{ .string = config.client_id });
        try result_obj.put("account", .{ .string = account });
        if (subject != null and subject.? == .string) try result_obj.put("subject", subject.?);
        return term.jsonOutput(std.json.Value{ .object = result_obj });
    }

    term.success("Authentication test passed. The stored session can access the Ace ID API.");
    term.fields(&.{
        .{ .label = "Issuer", .value = config.issuer },
        .{ .label = "Client ID", .value = config.client_id },
        .{ .label = "Account", .value = account },
        .{ .label = "Subject", .value = if (subject != null and subject.? == .string) subject.?.string else null },
    });
}

// ---- apps -------------------------------------------------------------------

const APPS_LIST_USAGE = "Usage: aid apps list [--search <text>] [--limit <n>] [--json]";
const APPS_CREATE_USAGE = "Usage: aid apps create --name <name> [--description <text>]";
const APPS_UPDATE_USAGE = "Usage: aid apps update <id> [--name <name>] [--description <text>]";
const APPS_GET_USAGE = "Usage: aid apps get <id> [--json]";
const APPS_DELETE_USAGE = "Usage: aid apps delete <id> [<id> ...]";

pub fn apps(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const sub = if (argv.len > 0) argv[0] else "";
    const rest = if (argv.len > 0) argv[1..] else argv[0..0];

    const is_help = rest.len == 1 and (std.mem.eql(u8, rest[0], "--help") or std.mem.eql(u8, rest[0], "-h"));
    if (sub.len == 0 or std.mem.eql(u8, sub, "help") or std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h")) {
        appsPrintHelp();
        return;
    }
    if (std.mem.eql(u8, sub, "list")) return if (is_help) helpLine(APPS_LIST_USAGE) else appsList(rest);
    if (std.mem.eql(u8, sub, "create")) return if (is_help) helpLine(APPS_CREATE_USAGE) else appsCreate(rest);
    if (std.mem.eql(u8, sub, "get")) return if (is_help) helpLine(APPS_GET_USAGE) else appsGet(rest);
    if (std.mem.eql(u8, sub, "update")) return if (is_help) helpLine(APPS_UPDATE_USAGE) else appsUpdate(rest);
    if (std.mem.eql(u8, sub, "delete")) return if (is_help) helpLine(APPS_DELETE_USAGE) else appsDelete(rest);
    return errmod.failMsg(std.fmt.allocPrint(alloc(), "Unknown apps subcommand: {s}", .{sub}) catch "Unknown apps subcommand.");
}

fn helpLine(usage: []const u8) error{AidFailure, OutOfMemory}!void {
    term.println(usage);
}

fn appsPrintHelp() void {
    term.clearScreen();
    term.showBanner(@import("../dispatch.zig").VERSION);
    term.usage(
        \\
        \\USAGE
        \\
        \\  aid apps <subcommand> [options]
        \\
        \\SUBCOMMANDS
        \\
    );
    term.commandList(&.{
        .{ .command = "list [--search <text>] [--limit <n>] [--json]", .description = "List/filter applications or emit JSON" },
        .{ .command = "create --name <name>", .description = "Create an application" },
        .{ .command = "get <id> [--json]", .description = "Show one application" },
        .{ .command = "update <id>", .description = "Update an application" },
        .{ .command = "delete <id>", .description = "Delete an application" },
    });
}

fn appsSearchable(app: std.json.Value) []const []const u8 {
    var out = std.ArrayList([]const u8).init(alloc());
    if (app == .object) {
        for ([_][]const u8{ "id", "name", "description" }) |key| {
            if (valueText(app.object.get(key))) |v| out.append(v) catch {};
        }
    }
    return out.items;
}

fn appsList(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const options = try parseListOptions(argv, APPS_LIST_USAGE);
    const response = try apiGetJson("/apps");
    try expectObjectArray(response, "The API returned an unexpected application list. Expected an array of application objects.");

    const apps_items = filterResources(response.array.items, options.search, options.limit, appsSearchable);

    if (options.json) {
        var projected = std.json.Array.init(alloc());
        for (apps_items) |app| {
            var object = std.json.ObjectMap.init(alloc());
            if (app == .object) {
                for ([_][]const u8{ "id", "name", "description", "created_at" }) |key| {
                    if (app.object.get(key)) |v| try object.put(key, v);
                }
            }
            try projected.append(std.json.Value{ .object = object });
        }
        return term.jsonOutput(std.json.Value{ .array = projected });
    }

    var rows = std.ArrayList([]const []const u8).init(alloc());
    for (apps_items) |app| {
        const name = blk: {
            if (app == .object) {
                if (app.object.get("name")) |v| {
                    if (v == .string and v.string.len != 0) break :blk v.string;
                }
            }
            break :blk "(unnamed)";
        };
        try rows.append(&.{ cell(if (app == .object) app.object.get("id") else null), name });
    }
    term.table(&.{ "ID", "NAME" }, rows.items);
}

fn appsCreate(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const options = [_]args_mod.Opt{
        args_mod.value("name", 'n'),
        args_mod.value("description", 'd'),
    };
    const parsed = switch (args_mod.parse(argv, &options)) {
        .ok => |p| p,
        .err => return errmod.failMsg(APPS_CREATE_USAGE),
    };
    if (parsed.positionals.items.len != 0) return errmod.failMsg(APPS_CREATE_USAGE);

    const name = nonEmpty(parsed.getValue("name")) orelse {
        return errmod.failMsg("--name is required.");
    };

    var body = std.json.ObjectMap.init(alloc());
    try body.put("name", .{ .string = name });
    if (parsed.getValue("description")) |description| {
        try body.put("description", .{ .string = description });
    }

    const app = try apiJson("POST", "/apps", term.jsonCompact(std.json.Value{ .object = body }));
    try expectObject(app, "The API returned an unexpected application response.");

    const created = blk: {
        if (app == .object) {
            if (app.object.get("name")) |v| {
                if (v == .string) break :blk v.string;
            }
        }
        break :blk name;
    };
    term.success(std.fmt.allocPrint(alloc(), "Created {s}", .{created}) catch "Created");
    term.fields(&.{
        .{ .label = "ID", .value = valueText(if (app == .object) app.object.get("id") else null) },
    });
}

fn appsGet(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    if (argv.len == 0) return errmod.failMsg(APPS_GET_USAGE);
    const raw_id = argv[0];
    const rest = argv[1..];
    const id = nonEmpty(raw_id) orelse return errmod.failMsg(APPS_GET_USAGE);
    // v1 accepts `--json` only as the second token.
    const as_json = blk: {
        if (rest.len == 0) break :blk false;
        if (rest.len == 1 and std.mem.eql(u8, rest[0], "--json")) break :blk true;
        return errmod.failMsg(APPS_GET_USAGE);
    };

    const path = std.fmt.allocPrint(alloc(), "/apps/{s}", .{encodeSegment(id)}) catch return error.OutOfMemory;
    const app = try apiGetJson(path);
    try expectObject(app, "The API returned an unexpected application response.");

    if (as_json) {
        var object = std.json.ObjectMap.init(alloc());
        if (app == .object) {
            for ([_][]const u8{ "id", "name", "description", "created_at" }) |key| {
                if (app.object.get(key)) |v| try object.put(key, v);
            }
        }
        return term.jsonOutput(std.json.Value{ .object = object });
    }

    term.fields(&.{
        .{ .label = "ID", .value = valueText(if (app == .object) app.object.get("id") else null) },
        .{ .label = "Name", .value = valueText(if (app == .object) app.object.get("name") else null) },
        .{ .label = "Description", .value = valueText(if (app == .object) app.object.get("description") else null) },
        .{ .label = "Created", .value = valueText(if (app == .object) app.object.get("created_at") else null) },
    });
}

fn appsUpdate(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    if (argv.len == 0) return errmod.failMsg(APPS_UPDATE_USAGE);
    const raw_id = argv[0];
    const rest = argv[1..];
    const id = nonEmpty(raw_id) orelse return errmod.failMsg(APPS_UPDATE_USAGE);

    const options = [_]args_mod.Opt{
        args_mod.value("name", 'n'),
        args_mod.value("description", 'd'),
    };
    const parsed = switch (args_mod.parse(rest, &options)) {
        .ok => |p| p,
        .err => return errmod.failMsg(APPS_UPDATE_USAGE),
    };
    if (parsed.positionals.items.len != 0) return errmod.failMsg(APPS_UPDATE_USAGE);

    var body = std.json.ObjectMap.init(alloc());
    if (parsed.getValue("name")) |name| {
        try body.put("name", .{ .string = name });
    }
    if (parsed.getValue("description")) |description| {
        try body.put("description", .{ .string = description });
    }
    if (body.count() == 0) {
        return errmod.failMsg("Nothing to update. Pass --name and/or --description.");
    }

    const path = std.fmt.allocPrint(alloc(), "/apps/{s}", .{encodeSegment(id)}) catch return error.OutOfMemory;
    const app = try apiJson("PATCH", path, term.jsonCompact(std.json.Value{ .object = body }));
    const name = blk: {
        if (app == .object) {
            if (app.object.get("name")) |v| {
                if (v == .string) break :blk v.string;
            }
        }
        if (parsed.getValue("name")) |n| break :blk n;
        break :blk id;
    };
    term.success(std.fmt.allocPrint(alloc(), "Updated {s}", .{name}) catch "Updated");
}

fn appsDelete(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    var ids = std.ArrayList([]const u8).init(alloc());
    for (argv) |id| {
        if (id.len != 0) ids.append(id) catch {};
    }
    if (ids.items.len == 0) return errmod.failMsg(APPS_DELETE_USAGE);

    for (ids.items) |id| {
        const path = std.fmt.allocPrint(alloc(), "/apps/{s}", .{encodeSegment(id)}) catch return error.OutOfMemory;
        const envelope = try envelopeFromApi(ffi.apiCall("DELETE", path, null));
        if (envelope.status == 404) {
            return errmod.failMsg(std.fmt.allocPrint(alloc(), "No app found with ID {s}", .{id}) catch "No app found.");
        }
        if (!isSuccessStatus(envelope.status)) {
            return errmod.failMsg(std.fmt.allocPrint(alloc(), "Delete failed ({d}) for {s}: {s}", .{
                envelope.status,
                id,
                envelope.error_detail orelse "",
            }) catch "Delete failed.");
        }
        term.success(std.fmt.allocPrint(alloc(), "Deleted {s}", .{id}) catch "Deleted");
    }
}

// ---- clients ----------------------------------------------------------------

const CLIENTS_LIST_USAGE = "Usage: aid clients list [--search <text>] [--limit <n>] [--json]";
const CLIENTS_CREATE_USAGE = "Usage: aid clients create --name <name> --redirect <uri> [--redirect <uri>...] [--scope <s>...] [--id <id>] [--public]";
const CLIENTS_GET_USAGE = "Usage: aid clients get <client_id> [--json]";
const CLIENTS_DELETE_USAGE = "Usage: aid clients delete <client_id>";
const CLIENTS_ROTATE_USAGE = "Usage: aid clients rotate-secret <client_id>";

pub fn clients(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const sub = if (argv.len > 0) argv[0] else "";
    const rest = if (argv.len > 0) argv[1..] else argv[0..0];

    const is_help = rest.len == 1 and (std.mem.eql(u8, rest[0], "--help") or std.mem.eql(u8, rest[0], "-h"));
    if (sub.len == 0 or std.mem.eql(u8, sub, "help") or std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h")) {
        clientsPrintHelp();
        return;
    }
    if (std.mem.eql(u8, sub, "list")) return if (is_help) helpLine(CLIENTS_LIST_USAGE) else clientsList(rest);
    if (std.mem.eql(u8, sub, "create")) return if (is_help) helpLine(CLIENTS_CREATE_USAGE) else clientsCreate(rest);
    if (std.mem.eql(u8, sub, "get")) return if (is_help) helpLine(CLIENTS_GET_USAGE) else clientsGet(rest);
    if (std.mem.eql(u8, sub, "delete")) return if (is_help) helpLine(CLIENTS_DELETE_USAGE) else clientsDelete(rest);
    if (std.mem.eql(u8, sub, "rotate-secret")) return if (is_help) helpLine(CLIENTS_ROTATE_USAGE) else clientsRotateSecret(rest);
    return errmod.failMsg(std.fmt.allocPrint(alloc(), "Unknown clients subcommand: {s}", .{sub}) catch "Unknown clients subcommand.");
}

fn clientsPrintHelp() void {
    term.clearScreen();
    term.showBanner(@import("../dispatch.zig").VERSION);
    term.usage(
        \\
        \\USAGE
        \\
        \\  aid clients <subcommand> [options]
        \\
        \\SUBCOMMANDS
        \\
    );
    term.commandList(&.{
        .{ .command = "list [--search <text>] [--limit <n>] [--json]", .description = "List/filter clients or emit JSON" },
        .{ .command = "create --name <n>", .description = "Create a client" },
        .{ .command = "get <client_id> [--json]", .description = "Show one client" },
        .{ .command = "delete <client_id>", .description = "Delete a client" },
        .{ .command = "rotate-secret <client_id>", .description = "Rotate the secret" },
    });
}

const LocalConfig = struct {
    client_id: ?[]const u8 = null,
    app_id: ?[]const u8 = null,
    redirect_uri: ?[]const u8 = null,
};

fn readLocalConfig() error{AidFailure}!?LocalConfig {
    const project_config = @import("../../config/project_config.zig");
    const paths = @import("../../config/paths.zig");
    const cwd = @import("../../config/projects.zig").currentDir() orelse return null;
    const file = paths.join(cwd, project_config.CONFIG_FILE);
    const object = project_config.read(file, project_config.CONFIG_FILE) catch {
        if (errmod.last_error) |le| {
            if (le.kind == .invalid_json) return null;
        }
        const msg = if (errmod.last_error) |le| le.message else "unreadable";
        return errmod.failMsg(std.fmt.allocPrint(alloc(), "Could not inspect local .aid.json: {s}", .{msg}) catch "Could not inspect local .aid.json.");
    };
    const doc = object orelse return null;
    return LocalConfig{
        .client_id = project_config.strField(doc, "client_id"),
        .app_id = project_config.strField(doc, "app_id"),
        .redirect_uri = project_config.strField(doc, "redirect_uri"),
    };
}

fn jsonStr(value: std.json.Value) []const u8 {
    if (value == .string) return value.string;
    return "";
}

fn relationshipStatus(client: std.json.ObjectMap, local: ?LocalConfig, apps_value: std.json.Value) []const u8 {
    const app_id = if (client.get("app_id")) |v| jsonStr(v) else "";
    var owner_exists = false;
    if (apps_value == .array) {
        for (apps_value.array.items) |app| {
            if (app == .object) {
                if (app.object.get("id")) |id| {
                    if (std.mem.eql(u8, jsonStr(id), app_id) and app_id.len != 0) owner_exists = true;
                }
            }
        }
    }

    var is_current = false;
    if (local) |l| {
        if (l.client_id) |current| {
            if (client.get("client_id")) |cid| {
                if (cid == .string) is_current = std.mem.eql(u8, current, cid.string);
            }
        }
    }

    var mislinked = false;
    if (is_current) {
        if (local) |l| {
            if (l.app_id) |local_app| {
                mislinked = app_id.len != 0 and !std.mem.eql(u8, local_app, app_id);
            }
        }
    }

    var redirect_mismatch = false;
    if (is_current) {
        if (local) |l| {
            if (l.redirect_uri) |redirect| {
                if (client.get("redirect_uris")) |uris_v| {
                    if (uris_v == .array) {
                        var found = false;
                        for (uris_v.array.items) |uri| {
                            if (uri == .string and std.mem.eql(u8, uri.string, redirect)) found = true;
                        }
                        redirect_mismatch = !found;
                    }
                }
            }
        }
    }

    if (mislinked) return "MISLINKED";
    if (app_id.len == 0 or !owner_exists) {
        if (app_id.len == 0) return "ORPHANED: no app";
        return "ORPHANED: app missing";
    }
    if (redirect_mismatch) return "REDIRECT MISMATCH";
    return "OK";
}

fn clientsSearchable(context: *const ListContext, client: std.json.Value) []const []const u8 {
    var out = std.ArrayList([]const u8).init(alloc());
    if (client != .object) return out.items;
    const obj = client.object;
    if (valueText(obj.get("client_id"))) |v| out.append(v) catch {};
    if (valueText(obj.get("name"))) |v| out.append(v) catch {};
    out.append(if (isPublicClient(obj)) "public" else "confidential") catch {};
    if (valueText(obj.get("app_id"))) |v| out.append(v) catch {};
    out.append(context.name) catch {};
    out.append(context.status) catch {};
    out.appendSlice(stringList(obj.get("redirect_uris"))) catch {};
    out.appendSlice(stringList(obj.get("scopes"))) catch {};
    return out.items;
}

const ListContext = struct { name: []const u8, status: []const u8 };

fn isPublicClient(obj: std.json.ObjectMap) bool {
    if (obj.get("public")) |v| {
        if (v == .bool) return v.bool;
    }
    return false;
}

fn clientsList(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const options = try parseListOptions(argv, CLIENTS_LIST_USAGE);

    // v1 started both reads in one Promise.all (clients declared first), so its
    // request order and error precedence were racy. v2 pins the declaration
    // order to stay deterministic.
    const clients_value = try apiGetJson("/clients");
    try expectObjectArray(clients_value, "The API returned an unexpected OAuth client list. Expected an array of client objects.");
    const apps_value = try apiGetJson("/apps");
    try expectObjectArray(apps_value, "The API returned an unexpected application list while resolving OAuth client ownership.");

    const local = try readLocalConfig();

    var contexts = std.ArrayList(ListContext).init(alloc());
    for (clients_value.array.items) |client| {
        const app_id = if (client == .object) (if (client.object.get("app_id")) |v| jsonStr(v) else "") else "";
        const name = blk: {
            if (apps_value == .array) {
                for (apps_value.array.items) |app| {
                    if (app == .object) {
                        if (app.object.get("id")) |id| {
                            if (std.mem.eql(u8, jsonStr(id), app_id)) {
                                if (app.object.get("name")) |nm| {
                                    if (nm == .string) break :blk nm.string;
                                }
                            }
                        }
                    }
                }
            }
            if (app_id.len == 0) break :blk "(unassigned)";
            break :blk app_id;
        };
        const status = if (client == .object) relationshipStatus(client.object, local, apps_value) else "OK";
        contexts.append(.{ .name = name, .status = status }) catch {};
    }

    // Filter with per-item context (search over client fields + name + status).
    const needle = options.search;
    var filtered_idx = std.ArrayList(usize).init(alloc());
    if (needle.len == 0) {
        for (clients_value.array.items, 0..) |_, idx| try filtered_idx.append(idx);
    } else {
        for (clients_value.array.items, 0..) |client, idx| {
            const hay = clientsSearchable(&contexts.items[idx], client);
            for (hay) |h| {
                const hay_lower = alloc().dupe(u8, h) catch @panic("out of memory");
                for (hay_lower, 0..) |ch, ci| hay_lower[ci] = std.ascii.toLower(ch);
                if (std.mem.indexOf(u8, hay_lower, needle) != null) {
                    try filtered_idx.append(idx);
                    break;
                }
            }
        }
    }
    var filtered = filtered_idx.items;
    if (options.limit) |l| {
        const take = @min(l, filtered.len);
        filtered = filtered[0..take];
    }

    if (options.json) {
        var projected = std.json.Array.init(alloc());
        for (filtered) |idx| {
            const client = clients_value.array.items[idx];
            const context = contexts.items[idx];
            var object = std.json.ObjectMap.init(alloc());
            if (client == .object) {
                for ([_][]const u8{ "client_id", "name", "public", "app_id" }) |key| {
                    if (client.object.get(key)) |v| try object.put(key, v);
                }
            }
            try object.put("application_name", .{ .string = context.name });
            try object.put("relationship_status", .{ .string = context.status });
            var redirect_mismatch = false;
            if (local != null and client == .object) {
                if (local.?.client_id != null) {
                    if (client.object.get("client_id")) |cid| {
                        if (cid == .string and std.mem.eql(u8, local.?.client_id.?, cid.string)) {
                            if (local.?.redirect_uri) |redirect| {
                                if (client.object.get("redirect_uris")) |uris_v| {
                                    if (uris_v == .array) {
                                        var found = false;
                                        for (uris_v.array.items) |uri| {
                                            if (uri == .string and std.mem.eql(u8, uri.string, redirect)) found = true;
                                        }
                                        redirect_mismatch = !found;
                                    }
                                }
                            }
                        }
                    }
                }
            }
            try object.put("redirect_uri_mismatch", .{ .bool = redirect_mismatch });
            if (client == .object) {
                for ([_][]const u8{ "redirect_uris", "scopes", "created_at" }) |key| {
                    if (client.object.get(key)) |v| try object.put(key, v);
                }
            }
            try projected.append(std.json.Value{ .object = object });
        }
        return term.jsonOutput(std.json.Value{ .array = projected });
    }

    var rows = std.ArrayList([]const []const u8).init(alloc());
    for (filtered) |idx| {
        const client = clients_value.array.items[idx];
        const context = contexts.items[idx];
        const client_type: []const u8 = if (client == .object and isPublicClient(client.object)) "public" else "confidential";
        try rows.append(&.{
            cell(if (client == .object) client.object.get("client_id") else null),
            cell(if (client == .object) client.object.get("name") else null),
            client_type,
            context.name,
            context.status,
        });
    }
    term.table(&.{ "CLIENT ID", "NAME", "TYPE", "APPLICATION", "RELATION" }, rows.items);
}

fn clientsCreate(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const options = [_]args_mod.Opt{
        args_mod.value("name", 'n'),
        args_mod.multi("redirect", 'r'),
        args_mod.multi("scope", 's'),
        args_mod.value("id", 'i'),
        args_mod.flag("public", 'p'),
    };
    const parsed = switch (args_mod.parse(argv, &options)) {
        .ok => |p| p,
        .err => return errmod.failMsg(CLIENTS_CREATE_USAGE),
    };
    if (parsed.positionals.items.len != 0) return errmod.failMsg(CLIENTS_CREATE_USAGE);

    const name = nonEmpty(parsed.getValue("name")) orelse {
        return errmod.failMsg("--name is required.");
    };
    const redirects = parsed.getValues("redirect");
    if (redirects.len == 0) {
        return errmod.failMsg("At least one --redirect is required.");
    }

    var body = std.json.ObjectMap.init(alloc());
    try body.put("name", .{ .string = name });
    var redirect_array = std.json.Array.init(alloc());
    for (redirects) |r| try redirect_array.append(.{ .string = r });
    try body.put("redirect_uris", std.json.Value{ .array = redirect_array });
    const scopes = parsed.getValues("scope");
    if (scopes.len != 0) {
        var scope_array = std.json.Array.init(alloc());
        for (scopes) |s| try scope_array.append(.{ .string = s });
        try body.put("scopes", std.json.Value{ .array = scope_array });
    }
    if (parsed.getValue("id")) |id| {
        try body.put("client_id", .{ .string = id });
    }
    if (parsed.getFlag("public")) {
        try body.put("public", .{ .bool = true });
    }

    const result = try apiJson("POST", "/clients", term.jsonCompact(std.json.Value{ .object = body }));
    try expectObject(result, "The API returned an unexpected OAuth client response.");

    const created = blk: {
        if (result == .object) {
            if (result.object.get("name")) |v| {
                if (v == .string) break :blk v.string;
            }
        }
        break :blk "client";
    };
    term.success(std.fmt.allocPrint(alloc(), "Created {s}", .{created}) catch "Created");

    const public = if (result == .object) isPublicClient(result.object) else false;
    term.fields(&.{
        .{ .label = "Client ID", .value = valueText(if (result == .object) result.object.get("client_id") else null) },
        .{ .label = "Type", .value = if (public) "public" else "confidential" },
    });

    if (result == .object) {
        if (result.object.get("client_secret")) |v| {
            if (v == .string) {
                term.fields(&.{.{ .label = "Client Secret", .value = v.string }});
                term.warn("Save this secret now. It will not be shown again.");
                term.println("");
            }
        }
    }
}

fn clientsGet(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    if (argv.len == 0) return errmod.failMsg(CLIENTS_GET_USAGE);
    const raw_id = argv[0];
    const rest = argv[1..];
    const as_json = blk: {
        if (rest.len == 0) break :blk false;
        if (rest.len == 1 and std.mem.eql(u8, rest[0], "--json")) break :blk true;
        return errmod.failMsg(CLIENTS_GET_USAGE);
    };
    const id = nonEmpty(raw_id) orelse return errmod.failMsg(CLIENTS_GET_USAGE);

    const path = std.fmt.allocPrint(alloc(), "/clients/{s}", .{encodeSegment(id)}) catch return error.OutOfMemory;
    const client = try apiGetJson(path);
    try expectObject(client, "The API returned an unexpected OAuth client response.");

    if (as_json) {
        var object = std.json.ObjectMap.init(alloc());
        if (client == .object) {
            for ([_][]const u8{ "client_id", "name", "public", "app_id", "redirect_uris", "scopes", "created_at" }) |key| {
                if (client.object.get(key)) |v| try object.put(key, v);
            }
        }
        return term.jsonOutput(std.json.Value{ .object = object });
    }

    const public = if (client == .object) isPublicClient(client.object) else false;
    term.fields(&.{
        .{ .label = "Client ID", .value = valueText(if (client == .object) client.object.get("client_id") else null) },
        .{ .label = "Name", .value = valueText(if (client == .object) client.object.get("name") else null) },
        .{ .label = "Type", .value = if (public) "public" else "confidential" },
        .{ .label = "Redirect URIs", .value = std.mem.join(alloc(), "\n", stringList(if (client == .object) client.object.get("redirect_uris") else null)) catch null },
        .{ .label = "Scopes", .value = std.mem.join(alloc(), " ", stringList(if (client == .object) client.object.get("scopes") else null)) catch null },
        .{ .label = "Created", .value = valueText(if (client == .object) client.object.get("created_at") else null) },
    });
}

fn clientsDelete(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    if (argv.len == 1 and (std.mem.eql(u8, argv[0], "--help") or std.mem.eql(u8, argv[0], "-h"))) {
        term.println(CLIENTS_DELETE_USAGE);
        return;
    }
    if (argv.len != 1) return errmod.failMsg(CLIENTS_DELETE_USAGE);
    const id = nonEmpty(argv[0]) orelse return errmod.failMsg(CLIENTS_DELETE_USAGE);

    const path = std.fmt.allocPrint(alloc(), "/clients/{s}", .{encodeSegment(id)}) catch return error.OutOfMemory;
    const envelope = try envelopeFromApi(ffi.apiCall("DELETE", path, null));
    if (envelope.status == 404) {
        return errmod.failMsg(std.fmt.allocPrint(alloc(), "No client found with ID {s}", .{id}) catch "No client found.");
    }
    if (!isSuccessStatus(envelope.status)) {
        return errmod.failMsg(std.fmt.allocPrint(alloc(), "Delete failed ({d}): {s}", .{
            envelope.status,
            envelope.error_detail orelse "",
        }) catch "Delete failed.");
    }
    term.success(std.fmt.allocPrint(alloc(), "Deleted {s}", .{id}) catch "Deleted");
}

fn clientsRotateSecret(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    if (argv.len == 1 and (std.mem.eql(u8, argv[0], "--help") or std.mem.eql(u8, argv[0], "-h"))) {
        term.println(CLIENTS_ROTATE_USAGE);
        return;
    }
    if (argv.len != 1) return errmod.failMsg(CLIENTS_ROTATE_USAGE);
    const id = nonEmpty(argv[0]) orelse return errmod.failMsg(CLIENTS_ROTATE_USAGE);

    const path = std.fmt.allocPrint(alloc(), "/clients/{s}/rotate-secret", .{encodeSegment(id)}) catch return error.OutOfMemory;
    const result = try apiJson("POST", path, null);
    try expectObject(result, "The API returned an unexpected OAuth client response.");

    const rotated = blk: {
        if (result == .object) {
            if (result.object.get("client_id")) |v| {
                if (v == .string) break :blk v.string;
            }
        }
        break :blk id;
    };
    term.success(std.fmt.allocPrint(alloc(), "Rotated secret for {s}", .{rotated}) catch "Rotated secret");
    term.fields(&.{
        .{ .label = "Client Secret", .value = valueText(if (result == .object) result.object.get("client_secret") else null) },
    });
    term.warn("Save this secret now. It will not be shown again.");
    term.warn("The previous secret is immediately invalid.");
    term.println("");
}
