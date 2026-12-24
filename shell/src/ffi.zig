//! ffi.zig — the C ABI boundary to the Rust `aid-core` staticlib.
//! Contract: include/aid_core.h. Plain types only (char*, int32_t).
//! Every string returned through out params must be freed with aidFree().

const std = @import("std");
const main_mod = @import("main.zig");

const alloc = main_mod.a;

pub const Status = enum(i32) { ok = 0, fail = 1, _ };

fn cstr(ptr: ?[*:0]const u8) []const u8 {
    const p = ptr orelse return "";
    return std.mem.span(p);
}

fn parseEnvelope(json_text: []const u8) std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, alloc(), json_text, .{}) catch std.json.Value{ .null = {} };
}

fn isSuccess(value: std.json.Value) bool {
    switch (value) {
        .object => |obj| {
            if (obj.get("ok")) |ok| {
                if (ok == .bool) return ok.bool;
            }
            return false;
        },
        else => return false,
    }
}

pub extern "c" fn aid_login_prepare(out_json: *?[*:0]u8) callconv(.C) i32;
pub extern "c" fn aid_login(authorize_url: ?[*:0]const u8, verifier: ?[*:0]const u8, state: ?[*:0]const u8, out_json: *?[*:0]u8) callconv(.C) i32;
pub extern "c" fn aid_logout(out_json: *?[*:0]u8) callconv(.C) i32;
pub extern "c" fn aid_me(out_json: *?[*:0]u8) callconv(.C) i32;
pub extern "c" fn aid_api_call(method: ?[*:0]const u8, path: ?[*:0]const u8, body_json: ?[*:0]const u8, out_json: *?[*:0]u8) callconv(.C) i32;
pub extern "c" fn aid_refresh(out_json: *?[*:0]u8) callconv(.C) i32;
pub extern "c" fn aid_token_status(out_json: *?[*:0]u8) callconv(.C) i32;
pub extern "c" fn aid_update_check(current_version: ?[*:0]const u8, out_json: *?[*:0]u8) callconv(.C) i32;
pub extern "c" fn aid_free(ptr: ?[*:0]u8) callconv(.C) void;

pub fn free(ptr: ?[*:0]u8) void {
    aid_free(ptr);
}

pub const CallResult = struct {
    status: i32,
    json: std.json.Value,
    raw: []const u8,

    pub fn ok(self: CallResult) bool {
        return self.status == 0 and isSuccess(self.json);
    }
};

fn runCall(status: i32, ptr: ?[*:0]u8) CallResult {
    const raw: []const u8 = if (ptr) |p| std.mem.span(p) else "";
    const value = parseEnvelope(raw);
    return .{ .status = status, .json = value, .raw = raw };
}

/// Bindings used by command modules; every binding releases the core string
/// after copying the parsed JSON into shell memory.
pub fn loginPrepare() CallResult {
    var out: ?[*:0]u8 = null;
    const status = aid_login_prepare(&out);
    defer free(out);
    return runCall(status, out);
}

/// Phase 2 of login. Empty `authorize_url`/`verifier`/`state` run phase 1
/// internally in the core (single-call usage).
pub fn login(authorize_url: []const u8, verifier: []const u8, state: []const u8) CallResult {
    var out: ?[*:0]u8 = null;
    const url_c: ?[*:0]const u8 = if (authorize_url.len != 0)
        (std.fmt.allocPrintZ(alloc(), "{s}", .{authorize_url}) catch null)
    else
        null;
    const verifier_c: ?[*:0]const u8 = if (verifier.len != 0)
        (std.fmt.allocPrintZ(alloc(), "{s}", .{verifier}) catch null)
    else
        null;
    const state_c: ?[*:0]const u8 = if (state.len != 0)
        (std.fmt.allocPrintZ(alloc(), "{s}", .{state}) catch null)
    else
        null;
    const status = aid_login(url_c, verifier_c, state_c, &out);
    defer free(out);
    return runCall(status, out);
}

pub fn logout() CallResult {
    var out: ?[*:0]u8 = null;
    const status = aid_logout(&out);
    defer free(out);
    return runCall(status, out);
}

pub fn me() CallResult {
    var out: ?[*:0]u8 = null;
    const status = aid_me(&out);
    defer free(out);
    return runCall(status, out);
}

pub fn refresh() CallResult {
    var out: ?[*:0]u8 = null;
    const status = aid_refresh(&out);
    defer free(out);
    return runCall(status, out);
}

pub fn apiCall(method: []const u8, path: []const u8, body: ?[]const u8) CallResult {
    var out: ?[*:0]u8 = null;
    const method_c = std.fmt.allocPrintZ(alloc(), "{s}", .{method}) catch return .{ .status = 1, .json = .null, .raw = "" };
    const path_c = std.fmt.allocPrintZ(alloc(), "{s}", .{path}) catch return .{ .status = 1, .json = .null, .raw = "" };
    const body_c: ?[*:0]const u8 = if (body) |b|
        (std.fmt.allocPrintZ(alloc(), "{s}", .{b}) catch null)
    else
        null;
    const status = aid_api_call(method_c, path_c, body_c, &out);
    defer free(out);
    return runCall(status, out);
}

pub fn tokenStatus() CallResult {
    var out: ?[*:0]u8 = null;
    const status = aid_token_status(&out);
    defer free(out);
    return runCall(status, out);
}

/// Read-only diagnostic probe (`PROBE:GET` convention): no token refresh,
/// no clear-on-401. `path` may be an absolute http(s) URL (unauthenticated)
/// or an API-relative path (Bearer attached only when a locally valid,
/// non-expired token exists). Envelope: {ok,status,body_json,body_text,
/// error_detail} or {ok:false,probe_error,message}.
pub fn apiProbeGet(path: []const u8) CallResult {
    return apiProbeMethod("PROBE:GET", path);
}

/// Release-lookup probe form (update::fetch_latest parity: 2 s deadline,
/// GitHub UA, up to 3 redirects, default body limit).
pub fn apiProbeFetch(url: []const u8) CallResult {
    return apiProbeMethod("PROBE:GET:FETCH", url);
}

fn apiProbeMethod(method: []const u8, path: []const u8) CallResult {
    const method_c = std.fmt.allocPrintZ(alloc(), "{s}", .{method}) catch return .{ .status = 1, .json = .null, .raw = "" };
    const path_c = std.fmt.allocPrintZ(alloc(), "{s}", .{path}) catch return .{ .status = 1, .json = .null, .raw = "" };
    var out: ?[*:0]u8 = null;
    const status = aid_api_call(method_c, path_c, null, &out);
    return runCall(status, out);
}

pub fn updateCheck(current_version: []const u8) CallResult {
    var out: ?[*:0]u8 = null;
    const version_c = std.fmt.allocPrintZ(alloc(), "{s}", .{current_version}) catch return .{ .status = 1, .json = .null, .raw = "" };
    const status = aid_update_check(version_c.ptr, &out);
    defer free(out);
    return runCall(status, out);
}

/// Extract the AidError-style message from a failed envelope, mirroring what
/// the Rust failure path would print.
pub fn errorMessage(value: std.json.Value) []const u8 {
    switch (value) {
        .object => |obj| {
            if (obj.get("error")) |e| {
                switch (e) {
                    .string => |s| return s,
                    .object => |eo| {
                        if (eo.get("message")) |m| {
                            if (m == .string) return m.string;
                        }
                    },
                    else => {},
                }
            }
            if (obj.get("message")) |m| {
                if (m == .string) return m.string;
            }
            return "The operation failed.";
        },
        else => return "The operation failed.",
    }
}

test "envelope parsing" {
    const v = parseEnvelope("{\"ok\":true}");
    try std.testing.expect(isSuccess(v));
    const bad = parseEnvelope("{\"ok\":false,\"error\":\"nope\"}");
    try std.testing.expect(!isSuccess(bad));
    try std.testing.expectEqualStrings("nope", errorMessage(bad));
}
