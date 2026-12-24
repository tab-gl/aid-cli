//! cli/commands/cache.zig — `aid cache`: inspect and safely clean supported
//! CLI cache files. Strictly operates on `update-check.json` and leftover
//! `*.tmp` files inside the aidc config directory. Never deletes
//! `tokens.json`, `tokens.json.lock`, or `.aid.json`.
//! Port of rust/crates/aid-cli/src/cli/commands/cache.rs.

const std = @import("std");
const main_mod = @import("../../main.zig");
const term = @import("../../term.zig");
const errmod = @import("../../err.zig");
const paths = @import("../../config/paths.zig");

const alloc = main_mod.a;

const USAGE = "Usage: aid cache <status|clean> [options]";
const CACHE_FILE = "update-check.json";

const CacheEntry = struct {
    name: []const u8,
    kind: []const u8,
    path: []const u8,
    bytes: u64,
    is_symlink: bool,
};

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
    if (std.mem.eql(u8, first, "status")) {
        return runStatus(rest);
    }
    if (std.mem.eql(u8, first, "clean")) {
        return runClean(rest);
    }
    return errmod.failMsg(std.fmt.allocPrint(alloc(), "Unknown cache subcommand: {s}\n{s}", .{ first, USAGE }) catch USAGE);
}

fn printHelp() void {
    term.println(USAGE);
    term.println("");
    term.println("SUBCOMMANDS");
    term.println("  status [--json]                     Show cache entries and byte sizes");
    term.println("  clean [--update] [--all] [--dry-run] [--json]");
    term.println("                                      Remove cached files (never removes tokens or .aid.json)");
}

fn collectEntries() error{AidFailure}!struct { dir: []const u8, entries: []CacheEntry } {
    const dir = try paths.configDir();
    var entries = std.ArrayList(CacheEntry).init(alloc());

    var d = std.fs.cwd().openDir(dir, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return .{ .dir = dir, .entries = entries.items },
        else => {
            errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not inspect cache directory {s}: {s}", .{ dir, @errorName(e) }) catch "Could not inspect cache directory.");
            return error.AidFailure;
        },
    };
    defer d.close();

    var it = d.iterate();
    while (it.next() catch null) |item| {
        const name = alloc().dupe(u8, item.name) catch continue;
        const kind: []const u8 = blk: {
            if (std.mem.eql(u8, name, CACHE_FILE)) break :blk "update";
            if (std.mem.endsWith(u8, name, ".tmp") and !std.mem.eql(u8, name, "tokens.json") and !std.mem.eql(u8, name, "tokens.json.lock")) break :blk "temp";
            continue;
        };
        const path = paths.join(dir, name);
        var link_target: [std.fs.max_path_bytes]u8 = undefined;
        const is_symlink = if (d.readLink(item.name, &link_target)) |_| true else |_| false;
        var bytes: u64 = 0;
        const stat = d.statFile(item.name) catch null;
        if (stat) |s| {
            if (s.kind == .file) bytes = s.size;
        }
        entries.append(.{ .name = name, .kind = kind, .path = path, .bytes = bytes, .is_symlink = is_symlink }) catch {};
    }
    std.mem.sort(CacheEntry, entries.items, {}, struct {
        fn lessThan(_: void, a: CacheEntry, b: CacheEntry) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);
    return .{ .dir = dir, .entries = entries.items };
}

fn runStatus(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    var as_json = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println("Usage: aid cache status [--json]");
            return;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else {
            return errmod.failMsg(std.fmt.allocPrint(alloc(), "Unknown flag for `aid cache status`: {s}\nUsage: aid cache status [--json]", .{arg}) catch "Unknown flag.");
        }
    }

    const collected = try collectEntries();
    var total_bytes: u64 = 0;
    for (collected.entries) |e| total_bytes += e.bytes;

    if (as_json) {
        var items = std.json.Array.init(alloc());
        for (collected.entries) |e| {
            var obj = std.json.ObjectMap.init(alloc());
            obj.put("name", .{ .string = e.name }) catch {};
            obj.put("kind", .{ .string = e.kind }) catch {};
            obj.put("bytes", .{ .integer = @intCast(e.bytes) }) catch {};
            obj.put("symlink", .{ .bool = e.is_symlink }) catch {};
            items.append(std.json.Value{ .object = obj }) catch {};
        }
        var root = std.json.ObjectMap.init(alloc());
        root.put("schema_version", .{ .integer = 1 }) catch {};
        root.put("directory", .{ .string = collected.dir }) catch {};
        root.put("total_bytes", .{ .integer = @intCast(total_bytes) }) catch {};
        root.put("entries", std.json.Value{ .array = items }) catch {};
        return term.jsonOutput(std.json.Value{ .object = root });
    }

    term.println(term.bold("Ace ID CLI Cache"));
    term.println(std.fmt.allocPrint(alloc(), "  {s:<12} {s}", .{ term.dim("Directory:"), collected.dir }) catch "");
    term.println(std.fmt.allocPrint(alloc(), "  {s:<12} {d} ({s})", .{ term.dim("Entries:"), collected.entries.len, term.formatBytes(@intCast(total_bytes)) }) catch "");
    for (collected.entries) |entry| {
        const suffix: []const u8 = if (entry.is_symlink) " [symlink]" else "";
        term.println(std.fmt.allocPrint(alloc(), "    - {s} ({s}, {d} bytes){s}", .{ entry.name, entry.kind, entry.bytes, suffix }) catch "");
    }
}

fn runClean(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    var only_update = false;
    var all = false;
    var dry_run = false;
    var as_json = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println("Usage: aid cache clean [--update] [--all] [--dry-run] [--json]");
            return;
        } else if (std.mem.eql(u8, arg, "--update")) {
            only_update = true;
        } else if (std.mem.eql(u8, arg, "--all")) {
            all = true;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else {
            return errmod.failMsg(std.fmt.allocPrint(alloc(), "Unknown flag for `aid cache clean`: {s}\nUsage: aid cache clean [--update] [--all] [--dry-run] [--json]", .{arg}) catch "Unknown flag.");
        }
    }
    const clean_all = all or !only_update;

    const collected = try collectEntries();
    var removed = std.ArrayList([]const u8).init(alloc());
    var skipped = std.ArrayList([]const u8).init(alloc());
    var freed_bytes: u64 = 0;

    for (collected.entries) |entry| {
        if (!clean_all and !std.mem.eql(u8, entry.kind, "update")) continue;
        if (entry.is_symlink) {
            skipped.append(entry.name) catch {};
            continue;
        }
        if (dry_run) {
            freed_bytes += entry.bytes;
            removed.append(entry.name) catch {};
            continue;
        }
        std.fs.cwd().deleteFile(entry.path) catch |e| {
            skipped.append(std.fmt.allocPrint(alloc(), "{s} ({s})", .{ entry.name, @errorName(e) }) catch entry.name) catch {};
            continue;
        };
        freed_bytes += entry.bytes;
        removed.append(entry.name) catch {};
    }

    if (as_json) {
        var root = std.json.ObjectMap.init(alloc());
        root.put("schema_version", .{ .integer = 1 }) catch {};
        root.put("dry_run", .{ .bool = dry_run }) catch {};
        root.put("directory", .{ .string = collected.dir }) catch {};
        root.put("removed", arrayValue(removed.items)) catch {};
        root.put("skipped", arrayValue(skipped.items)) catch {};
        root.put("freed_bytes", .{ .integer = @intCast(freed_bytes) }) catch {};
        return term.jsonOutput(std.json.Value{ .object = root });
    }

    if (removed.items.len == 0) {
        term.success("Cache is already clean.");
    } else if (dry_run) {
        term.info(std.fmt.allocPrint(alloc(), "Would remove {d} cache file(s), reclaiming {s} (dry run).", .{ removed.items.len, term.formatBytes(@intCast(freed_bytes)) }) catch "");
    } else {
        term.success(std.fmt.allocPrint(alloc(), "Removed {d} cache file(s), freed {s}.", .{ removed.items.len, term.formatBytes(@intCast(freed_bytes)) }) catch "");
    }
    for (skipped.items) |name| {
        term.warn(std.fmt.allocPrint(alloc(), "Skipped {s} (symlink or unreadable).", .{name}) catch "");
    }
}

fn arrayValue(items: []const []const u8) std.json.Value {
    var arr = std.json.Array.init(alloc());
    for (items) |item| arr.append(.{ .string = item }) catch {};
    return std.json.Value{ .array = arr };
}
