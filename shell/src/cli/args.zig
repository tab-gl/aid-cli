//! cli/args.zig — a small, strict argument parser.
//! Faithful port of rust/crates/aid-cli/src/cli/args.rs (via Blood reference).
//! v1 used Node's `util.parseArgs` strict mode: unknown options are errors,
//! `--opt value`, `--opt=value`, `-o value` and `-o=value` accepted, flags take
//! no value, repeated options accumulate only when declared as multiple.

const std = @import("std");
const main_mod = @import("../main.zig");

const alloc = main_mod.a;

pub const Kind = enum { flag, value, multi };

pub const Opt = struct {
    long: []const u8,
    short: ?u8 = null,
    kind: Kind,
};

pub fn flag(long: []const u8, short: ?u8) Opt {
    return .{ .long = long, .short = short, .kind = .flag };
}

pub fn value(long: []const u8, short: ?u8) Opt {
    return .{ .long = long, .short = short, .kind = .value };
}

pub fn multi(long: []const u8, short: ?u8) Opt {
    return .{ .long = long, .short = short, .kind = .multi };
}

pub const Parsed = struct {
    flags: std.StringArrayHashMap(bool),
    values: std.StringArrayHashMap(std.ArrayList([]const u8)),
    positionals: std.ArrayList([]const u8),

    pub fn init() Parsed {
        return .{
            .flags = std.StringArrayHashMap(bool).init(alloc()),
            .values = std.StringArrayHashMap(std.ArrayList([]const u8)).init(alloc()),
            .positionals = std.ArrayList([]const u8).init(alloc()),
        };
    }

    pub fn getFlag(self: *const Parsed, long: []const u8) bool {
        return self.flags.get(long) orelse false;
    }

    /// Single value; a later occurrence replaces an earlier one.
    pub fn getValue(self: *const Parsed, long: []const u8) ?[]const u8 {
        if (self.values.get(long)) |vals| {
            if (vals.items.len > 0) return vals.items[vals.items.len - 1];
        }
        return null;
    }

    pub fn getValues(self: *const Parsed, long: []const u8) []const []const u8 {
        if (self.values.get(long)) |vals| return vals.items;
        return &.{};
    }
};

pub const ParseError = error{UnknownOption, MissingValue, FlagWithValue};

pub const ParseResult = union(enum) {
    ok: Parsed,
    err: struct { message: []const u8 },
};

/// Parse `args` against `options`. Mirrors args::parse exactly, including
/// error strings.
pub fn parse(args: []const []const u8, options: []const Opt) ParseResult {
    var parsed = Parsed.init();
    var index: usize = 0;
    var only_positionals = false;

    while (index < args.len) {
        const token = args[index];
        index += 1;

        if (only_positionals) {
            parsed.positionals.append(token) catch return .{ .err = .{ .message = "out of memory" } };
            continue;
        }
        if (std.mem.eql(u8, token, "--")) {
            only_positionals = true;
            continue;
        }

        if (std.mem.startsWith(u8, token, "--")) {
            const long = token[2..];
            var name: []const u8 = long;
            var inline_value: ?[]const u8 = null;
            if (std.mem.indexOfScalar(u8, long, '=')) |eq| {
                name = long[0..eq];
                inline_value = long[eq + 1 ..];
            }
            const option = findLong(options, name) orelse {
                return .{ .err = .{ .message = std.fmt.allocPrint(alloc(), "Unknown option: --{s}", .{name}) catch "Unknown option" } };
            };
            if (apply(&parsed, option, inline_value, args, &index)) |msg| {
                return .{ .err = .{ .message = msg } };
            }
            continue;
        }

        if (token.len > 1 and token[0] == '-') {
            const body = token[1..];
            const short = body[0];
            const option = findShort(options, short) orelse {
                return .{ .err = .{ .message = std.fmt.allocPrint(alloc(), "Unknown option: -{c}", .{short}) catch "Unknown option" } };
            };
            const rest = body[1..];
            const inline_value: ?[]const u8 = if (rest.len == 0) null else if (rest[0] == '=') rest[1..] else rest;
            if (apply(&parsed, option, inline_value, args, &index)) |msg| {
                return .{ .err = .{ .message = msg } };
            }
            continue;
        }

        parsed.positionals.append(token) catch return .{ .err = .{ .message = "out of memory" } };
    }

    return .{ .ok = parsed };
}

fn findLong(options: []const Opt, name: []const u8) ?Opt {
    for (options) |o| {
        if (std.mem.eql(u8, o.long, name)) return o;
    }
    return null;
}

fn findShort(options: []const Opt, short: u8) ?Opt {
    for (options) |o| {
        if (o.short) |s| {
            if (s == short) return o;
        }
    }
    return null;
}

/// Returns null on success or the error message.
fn apply(parsed: *Parsed, option: Opt, inline_value: ?[]const u8, args: []const []const u8, index: *usize) ?[]const u8 {
    switch (option.kind) {
        .flag => {
            if (inline_value != null) {
                return std.fmt.allocPrint(alloc(), "Option --{s} does not take a value", .{option.long}) catch "Option does not take a value";
            }
            parsed.flags.put(option.long, true) catch return "out of memory";
            return null;
        },
        .value, .multi => {
            const val: []const u8 = blk: {
                if (inline_value) |v| break :blk v;
                if (index.* >= args.len) {
                    break :blk null;
                }
                const next = args[index.*];
                index.* += 1;
                break :blk next;
            } orelse {
                return std.fmt.allocPrint(alloc(), "Option --{s} requires a value", .{option.long}) catch "Option requires a value";
            };
            const entry = parsed.values.getOrPut(option.long) catch return "out of memory";
            if (!entry.found_existing) {
                entry.value_ptr.* = std.ArrayList([]const u8).init(alloc());
            }
            if (option.kind == .value) {
                entry.value_ptr.clearRetainingCapacity();
            }
            entry.value_ptr.append(val) catch return "out of memory";
            return null;
        },
    }
}

// ---- tests -----------------------------------------------------------------

const TEST_OPTIONS = [_]Opt{
    flag("force", 'f'),
    value("name", 'n'),
    multi("scope", 's'),
    flag("dry-run", null),
    value("redirect", 'r'),
};

fn strArray(comptime strings: []const []const u8) []const []const u8 {
    return strings;
}

test "long and short values are equivalent" {
    const long = parse(strArray(&.{ "--name", "app" }), &TEST_OPTIONS).ok;
    try std.testing.expectEqualStrings("app", long.getValue("name").?);
    const short = parse(strArray(&.{ "-n", "app" }), &TEST_OPTIONS).ok;
    try std.testing.expectEqualStrings("app", short.getValue("name").?);
    const inline_v = parse(strArray(&.{"--name=app"}), &TEST_OPTIONS).ok;
    try std.testing.expectEqualStrings("app", inline_v.getValue("name").?);
    const attached = parse(strArray(&.{"-napp"}), &TEST_OPTIONS).ok;
    try std.testing.expectEqualStrings("app", attached.getValue("name").?);
}

test "repeated values keep the last and multi keeps all" {
    const last = parse(strArray(&.{ "-n", "a", "-n", "b" }), &TEST_OPTIONS).ok;
    try std.testing.expectEqualStrings("b", last.getValue("name").?);
    const multi_parsed = parse(strArray(&.{ "-s", "openid", "-s", "email" }), &TEST_OPTIONS).ok;
    try std.testing.expectEqual(@as(usize, 2), multi_parsed.getValues("scope").len);
    try std.testing.expectEqualStrings("openid", multi_parsed.getValues("scope")[0]);
    try std.testing.expectEqualStrings("email", multi_parsed.getValues("scope")[1]);
}

test "positionals are collected in order" {
    const p = parse(strArray(&.{ "app-1", "app-2", "--force" }), &TEST_OPTIONS).ok;
    try std.testing.expectEqual(@as(usize, 2), p.positionals.items.len);
    try std.testing.expectEqualStrings("app-1", p.positionals.items[0]);
    try std.testing.expectEqualStrings("app-2", p.positionals.items[1]);
}

test "double dash stops option parsing" {
    const p = parse(strArray(&.{ "--", "--force" }), &TEST_OPTIONS).ok;
    try std.testing.expect(!p.getFlag("force"));
    try std.testing.expectEqualStrings("--force", p.positionals.items[0]);
}

fn isErr(result: ParseResult) bool {
    return switch (result) {
        .err => true,
        .ok => false,
    };
}

test "unknown options are errors" {
    try std.testing.expect(isErr(parse(strArray(&.{"--nope"}), &TEST_OPTIONS)));
    try std.testing.expect(isErr(parse(strArray(&.{"-z"}), &TEST_OPTIONS)));
}

test "missing values are errors" {
    try std.testing.expect(isErr(parse(strArray(&.{"--name"}), &TEST_OPTIONS)));
}

test "flags reject values" {
    try std.testing.expect(isErr(parse(strArray(&.{"--force=1"}), &TEST_OPTIONS)));
}
