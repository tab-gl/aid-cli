//! doctor/mod.zig — `aid doctor` (diagnostics engine).
//!
//! STATUS (this segment): the 2,975-line Rust doctor (mod/engine/repair/
//! report + 4 check files) is scheduled as its own focused port step — it is
//! the largest single subsystem after the shell core. This module provides the
//! category list (shared with completions/suggest) and the argument surface,
//! and returns an explicit pending-port error instead of pretending to run
//! checks. Do not present its output as a doctor report.

const std = @import("std");
const main_mod = @import("../main.zig");
const term = @import("../term.zig");
const errmod = @import("../err.zig");
const args_mod = @import("../cli/args.zig");

const alloc = main_mod.a;

/// Canonical diagnostic categories in engine order (doctor::Category::ALL).
pub const CATEGORY_NAMES = [_][]const u8{
    "environment", "installation", "auth", "network", "project",
    "sdk",         "filesystem",   "config", "updates",
};

pub const SCHEMA_VERSION: u32 = 1;

pub const USAGE =
    "Usage: aid doctor [--verbose] [--json] [--fix] [--dry-run] [--yes] [--offline] [--report] [--check <category>...]";

const OPTIONS = [_]args_mod.Opt{
    args_mod.flag("verbose", null),
    args_mod.flag("json", null),
    args_mod.flag("fix", null),
    args_mod.flag("dry-run", null),
    args_mod.flag("yes", 'y'),
    args_mod.flag("offline", null),
    args_mod.flag("report", null),
    args_mod.multi("check", null),
    args_mod.flag("help", 'h'),
};

/// Parse a category name (doctor::Category::parse).
pub fn parseCategory(raw: []const u8) ?[]const u8 {
    var buf: [64]u8 = undefined;
    if (raw.len >= buf.len) return null;
    const lowered = std.ascii.lowerString(buf[0..raw.len], raw);
    const pairs = [_]struct { names: []const []const u8, canonical: []const u8 }{
        .{ .names = &.{ "environment", "env" }, .canonical = "environment" },
        .{ .names = &.{ "installation", "install" }, .canonical = "installation" },
        .{ .names = &.{ "auth", "authentication" }, .canonical = "auth" },
        .{ .names = &.{ "network", "net" }, .canonical = "network" },
        .{ .names = &.{"project"}, .canonical = "project" },
        .{ .names = &.{"sdk"}, .canonical = "sdk" },
        .{ .names = &.{ "filesystem", "fs" }, .canonical = "filesystem" },
        .{ .names = &.{ "configuration", "config" }, .canonical = "configuration" },
        .{ .names = &.{ "updates", "update" }, .canonical = "updates" },
    };
    for (pairs) |pair| {
        for (pair.names) |name| {
            if (std.mem.eql(u8, lowered, name)) return pair.canonical;
        }
    }
    return null;
}

pub fn run(argv: []const []const u8) error{AidFailure}!void {
    const parsed = switch (args_mod.parse(argv, &OPTIONS)) {
        .ok => |p| p,
        .err => |e| {
            errmod.last_error = errmod.newError(e.message);
            return error.AidFailure;
        },
    };
    if (parsed.getFlag("help")) {
        term.println(USAGE);
        return;
    }
    for (parsed.getValues("check")) |check| {
        if (parseCategory(check) == null) {
            errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Unknown doctor category: {s}. Valid categories: {s}.", .{ check, joinCategories() }) catch "Unknown doctor category.");
            return error.AidFailure;
        }
    }
    errmod.last_error = errmod.newError(
        "aid doctor is not available in this build yet. Use the Rust aid binary (aid-cli v2.1.x) for diagnostics; the Zig doctor engine is being ported.",
    );
    return error.AidFailure;
}

fn joinCategories() []const u8 {
    return std.mem.join(alloc(), ", ", &CATEGORY_NAMES) catch "";
}

test "parses categories" {
    try std.testing.expectEqualStrings("environment", parseCategory("ENV").?);
    try std.testing.expectEqualStrings("filesystem", parseCategory("fs").?);
    try std.testing.expectEqualStrings("updates", parseCategory("update").?);
    try std.testing.expect(parseCategory("nope") == null);
}
