//! cli/commands/project.zig — manage and switch between registered Ace ID
//! projects. Port of rust/crates/aid-cli/src/cli/commands/project.rs.

const std = @import("std");
const main_mod = @import("../../main.zig");
const term = @import("../../term.zig");
const errmod = @import("../../err.zig");
const projects = @import("../../config/projects.zig");
const project_config = @import("../../config/project_config.zig");
const config_mod = @import("../../config/config.zig");
const paths = @import("../../config/paths.zig");

const alloc = main_mod.a;
const ProjectHealth = projects.ProjectHealth;
const ProjectEntry = projects.ProjectEntry;

const USAGE = "Usage: aid project <list|current|switch|add|remove|prune> [options]";

pub fn run(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    if (argv.len == 0) {
        printHelp();
        errmod.last_error = errmod.withKind(.usage, USAGE);
        return error.AidFailure;
    }
    const first = argv[0];
    if (std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "help")) {
        printHelp();
        return;
    }
    const rest = argv[1..];
    if (std.mem.eql(u8, first, "list") or std.mem.eql(u8, first, "ls")) return runList(rest);
    if (std.mem.eql(u8, first, "current")) return runCurrent(rest);
    if (std.mem.eql(u8, first, "switch") or std.mem.eql(u8, first, "use")) return runSwitch(rest);
    if (std.mem.eql(u8, first, "add")) return runAdd(rest);
    if (std.mem.eql(u8, first, "remove") or std.mem.eql(u8, first, "rm")) return runRemove(rest);
    if (std.mem.eql(u8, first, "prune")) return runPrune(rest);
    errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unknown project subcommand: {s}\n{s}", .{ first, USAGE }) catch USAGE);
    return error.AidFailure;
}

fn printHelp() void {
    term.println(USAGE);
    term.println("");
    term.println("SUBCOMMANDS");
    term.println("  list [--json]                              List registered projects and link health");
    term.println("  current [--json]                           Show the active or current-directory project");
    term.println("  switch <name|path> [--print-path] [--json] Validate and switch the active project");
    term.println("  add [path] [--name <name>] [--json]        Register a project folder containing .aid.json");
    term.println("  remove <name|path> [--json]                Remove a project from the local registry");
    term.println("  prune [--dry-run] [--json]                 Remove stale/missing entries from the registry");
}

fn activeIssuer() ?[]const u8 {
    const config = config_mod.fromEnv() catch return null;
    return config.issuer;
}

fn validatedProjectToJson(v: projects.ValidatedProject) std.json.Value {
    var obj = std.json.ObjectMap.init(alloc());
    obj.put("entry", projects.entryToJson(v.entry)) catch {};
    obj.put("health", .{ .string = v.health.asStr() }) catch {};
    obj.put("active", .{ .bool = v.active }) catch {};
    obj.put("detail", .{ .string = v.detail }) catch {};
    return std.json.Value{ .object = obj };
}

fn runList(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    var as_json = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println("Usage: aid project list [--json]");
            return;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unknown flag: {s}\nUsage: aid project list [--json]", .{arg}) catch "Unknown flag.");
            return error.AidFailure;
        }
    }
    const registry = try projects.load();
    const issuer = activeIssuer();
    var validated = std.ArrayList(projects.ValidatedProject).init(alloc());
    for (registry.projects.items) |entry| {
        validated.append(projects.validateEntry(entry, registry.active, issuer)) catch {};
    }

    if (as_json) {
        var arr = std.json.Array.init(alloc());
        for (validated.items) |v| arr.append(validatedProjectToJson(v)) catch {};
        var root = std.json.ObjectMap.init(alloc());
        try root.put("schema_version", .{ .integer = 1 });
        try root.put("active", if (registry.active) |a| std.json.Value{ .string = a } else .null);
        try root.put("projects", std.json.Value{ .array = arr });
        return term.jsonOutput(std.json.Value{ .object = root });
    }

    if (validated.items.len == 0) {
        return term.info("No projects registered yet. Run `aid setup`, `aid link <app_id>`, or `aid project add`.");
    }

    var rows = std.ArrayList([]const []const u8).init(alloc());
    var stale: usize = 0;
    for (validated.items) |v| {
        if (v.health != .ok) stale += 1;
        const name = if (v.active)
            std.fmt.allocPrint(alloc(), "* {s}", .{v.entry.name}) catch v.entry.name
        else
            v.entry.name;
        try rows.append(&.{
            name,
            v.entry.app_id orelse "—",
            v.health.asStr(),
            v.entry.path,
        });
    }
    term.table(&.{ "NAME", "APP ID", "STATUS", "PATH" }, rows.items);
    if (stale > 0) {
        term.warn(std.fmt.allocPrint(alloc(), "{d} project link(s) need attention. Run `aid project prune` to remove missing links.", .{stale}) catch "");
    }
}

fn runCurrent(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    var as_json = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println("Usage: aid project current [--json]");
            return;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unknown flag: {s}\nUsage: aid project current [--json]", .{arg}) catch "Unknown flag.");
            return error.AidFailure;
        }
    }

    const cwd = projects.currentDir() orelse {
        return errmod.failMsg("Could not inspect project directory.");
    };
    const issuer = activeIssuer();
    const cwd_cfg = paths.join(cwd, project_config.CONFIG_FILE);

    if (project_config.read(cwd_cfg, project_config.CONFIG_FILE) catch null) |doc| {
        const entry = projects.entryFromDir(cwd, null, doc);
        const validated = projects.validateEntry(entry, entry.path, issuer);
        if (as_json) {
            var root = std.json.ObjectMap.init(alloc());
            try root.put("schema_version", .{ .integer = 1 });
            try root.put("source", .{ .string = "cwd" });
            try root.put("project", validatedProjectToJson(validated));
            return term.jsonOutput(std.json.Value{ .object = root });
        }
        term.fields(&.{
            .{ .label = "Project", .value = entry.name },
            .{ .label = "Source", .value = "current directory" },
            .{ .label = "App ID", .value = entry.app_id },
            .{ .label = "Client ID", .value = entry.client_id },
            .{ .label = "Issuer", .value = entry.issuer },
            .{ .label = "Status", .value = validated.health.asStr() },
            .{ .label = "Path", .value = entry.path },
        });
        return;
    }

    const registry = try projects.load();
    if (registry.active) |active| {
        for (registry.projects.items) |entry| {
            if (!std.mem.eql(u8, entry.path, active)) continue;
            const validated = projects.validateEntry(entry, active, issuer);
            if (as_json) {
                var root = std.json.ObjectMap.init(alloc());
                try root.put("schema_version", .{ .integer = 1 });
                try root.put("source", .{ .string = "registry" });
                try root.put("project", validatedProjectToJson(validated));
                return term.jsonOutput(std.json.Value{ .object = root });
            }
            term.fields(&.{
                .{ .label = "Project", .value = entry.name },
                .{ .label = "Source", .value = "active registry entry" },
                .{ .label = "App ID", .value = entry.app_id },
                .{ .label = "Client ID", .value = entry.client_id },
                .{ .label = "Issuer", .value = entry.issuer },
                .{ .label = "Status", .value = validated.health.asStr() },
                .{ .label = "Path", .value = entry.path },
            });
            if (validated.health != .ok) {
                term.warn(validated.detail);
            }
            return;
        }
    }

    if (as_json) {
        var root = std.json.ObjectMap.init(alloc());
        try root.put("schema_version", .{ .integer = 1 });
        try root.put("source", .{ .string = "none" });
        try root.put("project", .null);
        return term.jsonOutput(std.json.Value{ .object = root });
    }
    term.info("No linked project in this directory and no active project selected.");
}

fn runAdd(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid project add [path] [--name <name>] [--json]";
    var target: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var as_json = false;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println(usage);
            return;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (std.mem.eql(u8, arg, "--name") or std.mem.eql(u8, arg, "-n")) {
            if (i + 1 >= argv.len) {
                errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "--name requires a value.\n{s}", .{usage}) catch usage);
                return error.AidFailure;
            }
            i += 1;
            name = argv[i];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unknown flag: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        } else if (target == null) {
            target = arg;
        } else {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unexpected argument: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        }
    }

    const dir = target orelse (projects.currentDir() orelse {
        return errmod.failMsg("Could not inspect project directory.");
    });
    const dir_stat = std.fs.cwd().statFile(dir) catch null;
    if (dir_stat == null or dir_stat.?.kind != .directory) {
        errmod.last_error = errmod.withKind(.not_found, std.fmt.allocPrint(alloc(), "Project directory does not exist: {s}", .{dir}) catch "Directory does not exist.");
        return error.AidFailure;
    }
    const cfg = paths.join(dir, project_config.CONFIG_FILE);
    const doc = (try project_config.read(cfg, project_config.CONFIG_FILE)) orelse {
        errmod.last_error = errmod.withKind(.project_not_linked, std.fmt.allocPrint(alloc(), "No {s} found in {s}.", .{ project_config.CONFIG_FILE, dir }) catch "No .aid.json found.");
        return error.AidFailure;
    };
    const entry = projects.entryFromDir(dir, name, doc);
    var registry = try projects.load();
    projects.upsert(&registry, entry, true);
    try projects.save(registry);

    if (as_json) {
        var root_obj = std.json.ObjectMap.init(alloc());
        try root_obj.put("schema_version", .{ .integer = 1 });
        try root_obj.put("added", projects.entryToJson(entry));
        return term.jsonOutput(std.json.Value{ .object = root_obj });
    }
    term.success(std.fmt.allocPrint(alloc(), "Registered project {s} ({s}).", .{ term.bold(entry.name), entry.path }) catch "Registered project.");
}

fn runSwitch(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid project switch <name|path> [--print-path] [--force] [--json]";
    var query: ?[]const u8 = null;
    var print_path = false;
    var force = false;
    var as_json = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println(usage);
            return;
        } else if (std.mem.eql(u8, arg, "--print-path")) {
            print_path = true;
        } else if (std.mem.eql(u8, arg, "--force") or std.mem.eql(u8, arg, "-f")) {
            force = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unknown flag: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        } else if (query == null) {
            query = arg;
        } else {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unexpected argument: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        }
    }
    const target = query orelse {
        errmod.last_error = errmod.withKind(.usage, usage);
        return error.AidFailure;
    };

    var registry = try projects.load();
    const idx = projects.findIndex(registry, target) orelse {
        errmod.last_error = errmod.withKind(.not_found, std.fmt.allocPrint(alloc(), "No registered project matching `{s}`. Run `aid project list` or `aid project add <path>`.", .{target}) catch "No matching project.");
        return error.AidFailure;
    };
    const entry = registry.projects.items[idx];
    const issuer = activeIssuer();
    const validated = projects.validateEntry(entry, entry.path, issuer);
    if ((validated.health == .missing_dir or validated.health == .missing_config or validated.health == .invalid_config) and !force) {
        errmod.last_error = errmod.withKind(.project_not_linked, std.fmt.allocPrint(alloc(), "Cannot switch to `{s}` ({s}): {s} Run `aid project prune` or pass --force.", .{ entry.name, validated.health.asStr(), validated.detail }) catch "Cannot switch.");
        return error.AidFailure;
    }

    registry.active = projects.canonicalString(entry.path);
    try projects.save(registry);

    if (print_path) {
        term.println(entry.path);
        return;
    }
    if (as_json) {
        var root_obj = std.json.ObjectMap.init(alloc());
        try root_obj.put("schema_version", .{ .integer = 1 });
        try root_obj.put("active", .{ .string = entry.path });
        try root_obj.put("project", validatedProjectToJson(validated));
        return term.jsonOutput(std.json.Value{ .object = root_obj });
    }
    term.success(std.fmt.allocPrint(alloc(), "Active project set to {s}.", .{term.bold(entry.name)}) catch "Active project set.");
    if (validated.health == .issuer_mismatch) {
        term.warn(validated.detail);
    }
    term.println(std.fmt.allocPrint(alloc(), "  {s} cd \"{s}\"", .{ term.dim("Shell:"), entry.path }) catch "");
}

fn runRemove(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid project remove <name|path> [--json]";
    var query: ?[]const u8 = null;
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
        } else if (query == null) {
            query = arg;
        } else {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unexpected argument: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        }
    }
    const target = query orelse {
        errmod.last_error = errmod.withKind(.usage, usage);
        return error.AidFailure;
    };
    var registry = try projects.load();
    const idx = projects.findIndex(registry, target) orelse {
        errmod.last_error = errmod.withKind(.not_found, std.fmt.allocPrint(alloc(), "No registered project matching `{s}`.", .{target}) catch "No matching project.");
        return error.AidFailure;
    };
    const removed = registry.projects.orderedRemove(idx);
    if (registry.active != null and std.mem.eql(u8, registry.active.?, removed.path)) {
        registry.active = null;
    }
    try projects.save(registry);
    if (as_json) {
        var root_obj = std.json.ObjectMap.init(alloc());
        try root_obj.put("schema_version", .{ .integer = 1 });
        try root_obj.put("removed", projects.entryToJson(removed));
        return term.jsonOutput(std.json.Value{ .object = root_obj });
    }
    term.success(std.fmt.allocPrint(alloc(), "Removed {s} from project registry.", .{removed.name}) catch "Removed.");
}

fn runPrune(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid project prune [--dry-run] [--json]";
    var dry_run = false;
    var as_json = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println(usage);
            return;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unknown flag: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        }
    }
    var registry = try projects.load();
    var removed = std.ArrayList(ProjectEntry).init(alloc());
    var kept = std.ArrayList(ProjectEntry).init(alloc());
    for (registry.projects.items) |entry| {
        const v = projects.validateEntry(entry, null, null);
        if (v.health == .missing_dir or v.health == .missing_config) {
            removed.append(entry) catch {};
        } else {
            kept.append(entry) catch {};
        }
    }
    if (!dry_run and removed.items.len != 0) {
        registry.projects = kept;
        if (registry.active) |active| {
            var still_present = false;
            for (registry.projects.items) |p| {
                if (std.mem.eql(u8, p.path, active)) still_present = true;
            }
            if (!still_present) registry.active = null;
        }
        try projects.save(registry);
    }
    if (as_json) {
        var arr = std.json.Array.init(alloc());
        for (removed.items) |entry| arr.append(projects.entryToJson(entry)) catch {};
        var root_obj = std.json.ObjectMap.init(alloc());
        try root_obj.put("schema_version", .{ .integer = 1 });
        try root_obj.put("dry_run", .{ .bool = dry_run });
        try root_obj.put("removed", std.json.Value{ .array = arr });
        return term.jsonOutput(std.json.Value{ .object = root_obj });
    }
    if (removed.items.len == 0) {
        term.success("All registered projects are present on disk.");
    } else if (dry_run) {
        term.info(std.fmt.allocPrint(alloc(), "Would remove {d} stale project entry/entries (dry run).", .{removed.items.len}) catch "");
    } else {
        term.success(std.fmt.allocPrint(alloc(), "Removed {d} stale project entry/entries.", .{removed.items.len}) catch "");
    }
}
