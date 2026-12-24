//! cli/commands/migrate.zig — inspect and migrate legacy `ace-id-cli` and
//! `ace-id-sdk` state. Port of rust/crates/aid-cli/src/cli/commands/migrate.rs.

const std = @import("std");
const main_mod = @import("../../main.zig");
const term = @import("../../term.zig");
const errmod = @import("../../err.zig");
const paths = @import("../../config/paths.zig");
const storage = @import("../../config/storage.zig");
const project_config = @import("../../config/project_config.zig");
const detect = @import("../../project/detect.zig");
const util = @import("../../util.zig");
const projects_mod = @import("../../config/projects.zig");

const alloc = main_mod.a;

const USAGE = "Usage: aid migrate [status|apply] [--dry-run] [--yes] [--json]";

const MigrationItem = struct {
    id: []const u8,
    kind: []const u8,
    target: []const u8,
    auto_applicable: bool,
    description: []const u8,
    command: ?[]const u8 = null,
};

const MigrationAction = struct {
    id: []const u8,
    applied: bool,
    message: []const u8,
};

const MigrationPlan = struct {
    config_dir: []const u8,
    tokens_present: bool,
    legacy_binaries: []const []const u8,
    legacy_config_dirs: []const []const u8,
    legacy_sdk_files: []const []const u8,
    upgrade_artifacts: []const []const u8,
    items: []const MigrationItem,
};

pub fn run(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    var apply = false;
    var dry_run = false;
    var assume_yes = false;
    var as_json = false;
    var sub_seen = false;

    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "help")) {
            term.println(USAGE);
            term.println("");
            term.println("SUBCOMMANDS");
            term.println("  status   Inspect legacy ace-id-cli / ace-id-sdk state without modifying files (default)");
            term.println("  apply    Apply safe automatic migrations (never overwrites existing tokens.json)");
            term.println("");
            term.println("OPTIONS");
            term.println("  --dry-run    Preview automatic migration changes without writing files");
            term.println("  --yes, -y    Skip confirmation prompt when applying migrations");
            term.println("  --json       Emit machine-readable JSON output");
            return;
        } else if (std.mem.eql(u8, arg, "status") and !sub_seen) {
            sub_seen = true;
            apply = false;
        } else if (std.mem.eql(u8, arg, "apply") and !sub_seen) {
            sub_seen = true;
            apply = true;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--yes") or std.mem.eql(u8, arg, "-y")) {
            assume_yes = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unknown argument for `aid migrate`: {s}\n{s}", .{ arg, USAGE }) catch USAGE);
            return error.AidFailure;
        }
    }

    const config_dir = try paths.configDir();
    const cwd = projects_mod.currentDir() orelse {
        return errmod.failMsg("Could not inspect project directory.");
    };
    const exe_dir = selfExeDir();
    const plan = try inspect(config_dir, cwd, exe_dir);

    var actions = std.ArrayList(MigrationAction).init(alloc());
    var auto_items = std.ArrayList(MigrationItem).init(alloc());
    for (plan.items) |item| {
        if (item.auto_applicable) auto_items.append(item) catch {};
    }

    if (apply and !dry_run and auto_items.items.len != 0) {
        var proceed = true;
        if (!(assume_yes or as_json or !@import("discover.zig").isInteractive())) {
            term.heading("MIGRATION PREVIEW");
            for (auto_items.items) |item| {
                term.println(std.fmt.allocPrint(alloc(), "  {s}  {s}", .{ term.bold(item.id), item.description }) catch "");
            }
            term.println("");
            proceed = term.confirm(std.fmt.allocPrint(alloc(), "  Apply {d} safe migration(s)? [y/N] ", .{auto_items.items.len}) catch "  Apply safe migration(s)? [y/N] ");
        }
        if (proceed) {
            actions = applyPlan(config_dir, cwd, plan);
        }
    }

    const tokens_after = blk: {
        const stat = std.fs.cwd().statFile(paths.join(config_dir, "tokens.json")) catch break :blk false;
        break :blk stat.kind == .file;
    };
    if (as_json) {
        var commands = std.json.Array.init(alloc());
        for (plan.items) |item| {
            if (item.command) |cmd| commands.append(.{ .string = cmd }) catch {};
        }
        var items = std.json.Array.init(alloc());
        for (plan.items) |item| {
            var obj = std.json.ObjectMap.init(alloc());
            try obj.put("id", .{ .string = item.id });
            try obj.put("kind", .{ .string = item.kind });
            try obj.put("target", .{ .string = item.target });
            try obj.put("auto_applicable", .{ .bool = item.auto_applicable });
            try obj.put("description", .{ .string = item.description });
            if (item.command) |cmd| try obj.put("command", .{ .string = cmd });
            try items.append(std.json.Value{ .object = obj });
        }
        var applied = std.json.Array.init(alloc());
        for (actions.items) |action| {
            var obj = std.json.ObjectMap.init(alloc());
            try obj.put("id", .{ .string = action.id });
            try obj.put("applied", .{ .bool = action.applied });
            try obj.put("message", .{ .string = action.message });
            try applied.append(std.json.Value{ .object = obj });
        }
        var root = std.json.ObjectMap.init(alloc());
        try root.put("schema_version", .{ .integer = 1 });
        try root.put("mode", .{ .string = if (apply and !dry_run) "apply" else "status" });
        try root.put("dry_run", .{ .bool = dry_run });
        try root.put("config_dir", .{ .string = plan.config_dir });
        try root.put("auth_preserved", .{ .bool = tokens_after });
        try root.put("legacy_binaries", strArray(plan.legacy_binaries));
        try root.put("legacy_config_dirs", strArray(plan.legacy_config_dirs));
        try root.put("legacy_sdk_files", strArray(plan.legacy_sdk_files));
        try root.put("upgrade_artifacts", strArray(plan.upgrade_artifacts));
        try root.put("items", std.json.Value{ .array = items });
        try root.put("applied", std.json.Value{ .array = applied });
        try root.put("commands", std.json.Value{ .array = commands });
        return term.jsonOutput(std.json.Value{ .object = root });
    }

    term.heading("MIGRATION STATUS");
    term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Config directory:"), 20), plan.config_dir }) catch "");
    term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{
        padChars(term.dim("Session preserved:"), 20),
        if (tokens_after) "yes (tokens.json present)" else "no saved session found",
    }) catch "");

    if (plan.items.len == 0) {
        term.success("No legacy `ace-id-cli` or `ace-id-sdk` migration items detected.");
        return;
    }

    term.println("");
    for (plan.items) |item| {
        const tag: []const u8 = if (item.auto_applicable) "[auto]" else "[manual]";
        term.println(std.fmt.allocPrint(alloc(), "  {s} {s}  {s}", .{ term.dim(tag), term.bold(item.id), item.description }) catch "");
        if (item.command) |cmd| {
            term.println(std.fmt.allocPrint(alloc(), "      {s} {s}", .{ term.dim("Run:"), cmd }) catch "");
        }
    }

    if (actions.items.len != 0) {
        term.println("");
        for (actions.items) |action| {
            if (action.applied) {
                term.success(std.fmt.allocPrint(alloc(), "{s}: {s}", .{ action.id, action.message }) catch "");
            } else {
                term.warn(std.fmt.allocPrint(alloc(), "{s}: {s}", .{ action.id, action.message }) catch "");
            }
        }
    } else if (auto_items.items.len != 0 and (!apply or dry_run)) {
        term.println("");
        term.info(std.fmt.allocPrint(alloc(), "Run `aid migrate apply` to apply {d} safe automatic migration(s).", .{auto_items.items.len}) catch "");
    }
}

fn strArray(items: []const []const u8) std.json.Value {
    var arr = std.json.Array.init(alloc());
    for (items) |item| arr.append(.{ .string = item }) catch {};
    return std.json.Value{ .array = arr };
}

/// Pad to `width` codepoints (Rust's `{:<20}` semantics on a plain label).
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

fn selfExeDir() ?[]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const exe = std.fs.selfExePath(&buffer) catch return null;
    const exe_dup = alloc().dupe(u8, exe) catch return null;
    const slash = std.mem.lastIndexOfScalar(u8, exe_dup, '/');
    if (slash) |i| return exe_dup[0..i];
    return null;
}

fn candidateLegacyConfigDirs(config_dir: []const u8) []const []const u8 {
    var dirs = std.ArrayList([]const u8).init(alloc());
    const parent_slash = std.mem.lastIndexOfScalar(u8, config_dir, '/');
    if (parent_slash) |i| {
        const parent = config_dir[0..i];
        for ([_][]const u8{ "ace-id", "ace-id-cli" }) |name| {
            const candidate = paths.join(parent, name);
            if (!std.mem.eql(u8, candidate, config_dir)) dirs.append(candidate) catch {};
        }
    }
    if (paths.homeDir()) |home| {
        for ([_][]const u8{ ".ace-id", ".ace-id-cli" }) |name| {
            const candidate = paths.join(home, name);
            var dup = false;
            for (dirs.items) |d| {
                if (std.mem.eql(u8, d, candidate)) dup = true;
            }
            if (!dup and !std.mem.eql(u8, candidate, config_dir)) dirs.append(candidate) catch {};
        }
    }
    return dirs.items;
}

fn isRegularFile(path: []const u8) bool {
    var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fs.cwd().readLink(path, &link_buffer)) |_| return false else |_| {}
    const stat = std.fs.cwd().statFile(path) catch return false;
    return stat.kind == .file;
}

/// Inspect legacy state. Exported for doctor's legacy-install check.
pub fn inspect(config_dir: []const u8, cwd: []const u8, exe_dir: ?[]const u8) error{AidFailure}!MigrationPlan {
    const tokens_path = paths.join(config_dir, "tokens.json");
    const tokens_present = isRegularFile(tokens_path);

    var legacy_binaries = std.ArrayList([]const u8).init(alloc());
    for (util.findCommands("ace-id-cli")) |p| legacy_binaries.append(p) catch {};

    var legacy_config_dirs = std.ArrayList([]const u8).init(alloc());
    for (candidateLegacyConfigDirs(config_dir)) |candidate| {
        var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fs.cwd().readLink(candidate, &link_buffer)) |_| continue else |_| {}
        const stat = std.fs.cwd().statFile(candidate) catch continue;
        if (stat.kind == .directory) legacy_config_dirs.append(candidate) catch {};
    }

    var legacy_sdk_files = std.ArrayList([]const u8).init(alloc());
    const aid_json = paths.join(cwd, project_config.CONFIG_FILE);
    var aid_json_has_legacy = false;
    if (project_config.read(aid_json, project_config.CONFIG_FILE) catch null) |doc| {
        if (doc.get("sdk")) |v| {
            if (v == .string and std.mem.eql(u8, v.string, detect.LEGACY_SDK_PACKAGE)) {
                aid_json_has_legacy = true;
                legacy_sdk_files.append(aid_json) catch {};
            }
        }
    }

    const pkg_json = paths.join(cwd, "package.json");
    var pkg_json_has_legacy = false;
    const raw_opt: ?[]const u8 = storage.readToStringChecked(pkg_json) catch null;
    if (raw_opt) |raw| {
        {
            if (std.json.parseFromSliceLeaky(std.json.Value, alloc(), raw, .{}) catch null) |parsed| {
                if (parsed == .object) {
                    const dep = detect.hasDependencyEntry(parsed.object, detect.LEGACY_SDK_PACKAGE);
                    if (dep) {
                        pkg_json_has_legacy = true;
                        legacy_sdk_files.append(pkg_json) catch {};
                    }
                }
            }
        }
    }

    var upgrade_artifacts = std.ArrayList([]const u8).init(alloc());
    if (exe_dir) |dir| {
        if (std.fs.cwd().openDir(dir, .{ .iterate = true })) |*d| {
            var dd = d.*;
            defer dd.close();
            var it = dd.iterate();
            while (it.next() catch null) |entry| {
                const name = entry.name;
                if ((std.mem.startsWith(u8, name, ".aid-backup-") or std.mem.startsWith(u8, name, ".aid-upgrade-")) and
                    std.mem.endsWith(u8, name, ".tmp"))
                {
                    upgrade_artifacts.append(paths.join(dir, name)) catch {};
                }
            }
        } else |_| {}
    }
    std.mem.sort([]const u8, upgrade_artifacts.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    var items = std.ArrayList(MigrationItem).init(alloc());
    if (legacy_binaries.items.len != 0) {
        items.append(.{
            .id = "cli.legacy_binary",
            .kind = "binary",
            .target = std.mem.join(alloc(), ", ", legacy_binaries.items) catch "",
            .auto_applicable = false,
            .description = std.fmt.allocPrint(alloc(), "Found legacy `ace-id-cli` binary ({s}). Your `aidc` configuration is shared automatically.", .{std.mem.join(alloc(), ", ", legacy_binaries.items) catch ""}) catch "",
            .command = "npm uninstall -g ace-id-cli && npm install -g @tab-gl/aid-cli",
        }) catch {};
    }

    for (legacy_config_dirs.items) |dir_str| {
        const legacy_tokens = paths.join(dir_str, "tokens.json");
        const has_legacy_tokens = isRegularFile(legacy_tokens);
        if (has_legacy_tokens and !tokens_present) {
            items.append(.{
                .id = "config.copy_legacy_tokens",
                .kind = "config",
                .target = dir_str,
                .auto_applicable = true,
                .description = std.fmt.allocPrint(alloc(), "Copy saved session from {s} into {s} (mode 0600, leaving legacy copy intact).", .{ dir_str, tokens_path }) catch "",
            }) catch {};
        } else if (has_legacy_tokens) {
            items.append(.{
                .id = "config.legacy_dir_present",
                .kind = "config",
                .target = dir_str,
                .auto_applicable = false,
                .description = std.fmt.allocPrint(alloc(), "Legacy config directory {s} exists alongside active {s}. Keeping active session untouched.", .{ dir_str, tokens_path }) catch "",
            }) catch {};
        }
    }

    if (aid_json_has_legacy) {
        items.append(.{
            .id = "project.update_sdk_field",
            .kind = "project",
            .target = aid_json,
            .auto_applicable = true,
            .description = std.fmt.allocPrint(alloc(), "Update `{s}` field `sdk` from `{s}` to `{s}`.", .{ project_config.CONFIG_FILE, detect.LEGACY_SDK_PACKAGE, detect.SDK_PACKAGE }) catch "",
        }) catch {};
    }

    if (pkg_json_has_legacy) {
        const manager = blk: {
            const project = detect.detectProjectIn(cwd) catch break :blk "npm";
            break :blk project.package_manager orelse "npm";
        };
        const cmd = if (std.mem.eql(u8, manager, "pnpm"))
            std.fmt.allocPrint(alloc(), "pnpm remove {s} && pnpm add {s}", .{ detect.LEGACY_SDK_PACKAGE, detect.SDK_PACKAGE }) catch ""
        else if (std.mem.eql(u8, manager, "yarn"))
            std.fmt.allocPrint(alloc(), "yarn remove {s} && yarn add {s}", .{ detect.LEGACY_SDK_PACKAGE, detect.SDK_PACKAGE }) catch ""
        else if (std.mem.eql(u8, manager, "bun"))
            std.fmt.allocPrint(alloc(), "bun remove {s} && bun add {s}", .{ detect.LEGACY_SDK_PACKAGE, detect.SDK_PACKAGE }) catch ""
        else
            std.fmt.allocPrint(alloc(), "npm uninstall {s} && npm install {s}", .{ detect.LEGACY_SDK_PACKAGE, detect.SDK_PACKAGE }) catch "";
        items.append(.{
            .id = "sdk.rename_dependency",
            .kind = "sdk",
            .target = pkg_json,
            .auto_applicable = false,
            .description = std.fmt.allocPrint(alloc(), "`package.json` depends on legacy `{s}` (renamed to `{s}`).", .{ detect.LEGACY_SDK_PACKAGE, detect.SDK_PACKAGE }) catch "",
            .command = cmd,
        }) catch {};
    }

    if (upgrade_artifacts.items.len != 0) {
        items.append(.{
            .id = "upgrade.leftover_artifacts",
            .kind = "upgrade",
            .target = std.mem.join(alloc(), ", ", upgrade_artifacts.items) catch "",
            .auto_applicable = false,
            .description = std.fmt.allocPrint(alloc(), "Found {d} leftover upgrade staging/backup file(s) from an interrupted upgrade.", .{upgrade_artifacts.items.len}) catch "",
            .command = "aid upgrade --rollback",
        }) catch {};
    }

    return MigrationPlan{
        .config_dir = config_dir,
        .tokens_present = tokens_present,
        .legacy_binaries = legacy_binaries.items,
        .legacy_config_dirs = legacy_config_dirs.items,
        .legacy_sdk_files = legacy_sdk_files.items,
        .upgrade_artifacts = upgrade_artifacts.items,
        .items = items.items,
    };
}

fn applyPlan(config_dir: []const u8, cwd: []const u8, plan: MigrationPlan) std.ArrayList(MigrationAction) {
    var actions = std.ArrayList(MigrationAction).init(alloc());
    var copied_tokens = false;

    for (plan.items) |item| {
        if (!item.auto_applicable) continue;
        if (std.mem.eql(u8, item.id, "config.copy_legacy_tokens")) {
            if (copied_tokens) continue;
            const src = paths.join(item.target, "tokens.json");
            const dst = paths.join(config_dir, "tokens.json");
            var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
            if (std.fs.cwd().readLink(dst, &link_buffer)) |_| {
                actions.append(.{ .id = item.id, .applied = false, .message = "Skipped because destination tokens.json already exists." }) catch {};
                continue;
            } else |_| {}
            if (std.fs.cwd().statFile(dst)) |_| {
                actions.append(.{ .id = item.id, .applied = false, .message = "Skipped because destination tokens.json already exists." }) catch {};
                continue;
            } else |_| {}
            var read_failed = false;
            const maybe_raw: ?[]const u8 = blk: {
                break :blk storage.readToStringChecked(src) catch {
                    read_failed = true;
                    break :blk null;
                };
            };
            if (maybe_raw) |raw| {
                if (storage.writeAtomic(dst, raw, storage.PRIVATE_FILE_MODE)) |_| {
                    copied_tokens = true;
                    actions.append(.{ .id = item.id, .applied = true, .message = std.fmt.allocPrint(alloc(), "Copied legacy tokens.json to {s}.", .{dst}) catch "" }) catch {};
                } else |_| {
                    const msg = if (errmod.last_error) |le| le.message else "write failed";
                    actions.append(.{ .id = item.id, .applied = false, .message = msg }) catch {};
                }
            } else if (maybe_raw == null and read_failed) {
                actions.append(.{ .id = item.id, .applied = false, .message = "Legacy tokens.json could not be read." }) catch {};
            } else {
                actions.append(.{ .id = item.id, .applied = false, .message = "Legacy tokens.json disappeared before copy." }) catch {};
            }
        } else if (std.mem.eql(u8, item.id, "project.update_sdk_field")) {
            const path = paths.join(cwd, project_config.CONFIG_FILE);
            const maybe_doc: ?project_config.Doc = project_config.read(path, project_config.CONFIG_FILE) catch null;
            if (maybe_doc) |doc_const| {
                var doc = doc_const;
                doc.put("sdk", .{ .string = detect.SDK_PACKAGE }) catch {};
                if (project_config.write(path, doc)) |_| {
                    actions.append(.{ .id = item.id, .applied = true, .message = std.fmt.allocPrint(alloc(), "Updated {s} sdk field to `{s}`.", .{ project_config.CONFIG_FILE, detect.SDK_PACKAGE }) catch "" }) catch {};
                } else |_| {
                    const msg = if (errmod.last_error) |le| le.message else "write failed";
                    actions.append(.{ .id = item.id, .applied = false, .message = msg }) catch {};
                }
            } else {
                const was_missing: bool = blk: {
                    _ = std.fs.cwd().access(path, .{}) catch break :blk true;
                    break :blk false;
                };
                if (was_missing) {
                    actions.append(.{ .id = item.id, .applied = false, .message = std.fmt.allocPrint(alloc(), "{s} no longer exists.", .{project_config.CONFIG_FILE}) catch "" }) catch {};
                } else {
                    const msg = if (errmod.last_error) |le| le.message else "read failed";
                    actions.append(.{ .id = item.id, .applied = false, .message = msg }) catch {};
                }
            }
        }
    }
    return actions;
}
