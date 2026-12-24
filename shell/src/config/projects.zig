//! config/projects.zig — local project registry for
//! `aid project <list|current|switch|add|remove|prune>`.
//! Stored in `<config_dir>/projects.json` (private mode 0600, atomic writes,
//! symlink-refused reads). Port of rust/crates/aid-core/src/config/projects.rs.

const std = @import("std");
const main_mod = @import("../main.zig");
const errmod = @import("../err.zig");
const storage = @import("storage.zig");
const paths = @import("paths.zig");
const project_config = @import("project_config.zig");
const util = @import("../util.zig");

const alloc = main_mod.a;

pub const PROJECTS_FILE = "projects.json";

pub const ProjectEntry = struct {
    name: []const u8,
    path: []const u8,
    app_id: ?[]const u8 = null,
    client_id: ?[]const u8 = null,
    issuer: ?[]const u8 = null,
    framework: ?[]const u8 = null,
    updated_at: []const u8,
};

pub const ProjectRegistry = struct {
    active: ?[]const u8 = null,
    projects: std.ArrayList(ProjectEntry),
};

pub const ProjectHealth = enum {
    ok,
    missing_dir,
    missing_config,
    invalid_config,
    issuer_mismatch,

    pub fn asStr(self: ProjectHealth) []const u8 {
        return switch (self) {
            .ok => "ok",
            .missing_dir => "missing_dir",
            .missing_config => "missing_config",
            .invalid_config => "invalid_config",
            .issuer_mismatch => "issuer_mismatch",
        };
    }
};

pub const ValidatedProject = struct {
    entry: ProjectEntry,
    health: ProjectHealth,
    active: bool,
    detail: []const u8,
};

pub fn registryPath(config_dir: []const u8) []const u8 {
    return paths.join(config_dir, PROJECTS_FILE);
}

fn emptyRegistry() ProjectRegistry {
    return .{ .active = null, .projects = std.ArrayList(ProjectEntry).init(alloc()) };
}

pub fn loadFrom(config_dir: []const u8) error{AidFailure}!ProjectRegistry {
    const path = registryPath(config_dir);
    const raw = try storage.readToStringChecked(path);
    if (raw == null) return emptyRegistry();
    const value = std.json.parseFromSliceLeaky(std.json.Value, alloc(), raw.?, .{}) catch {
        errmod.last_error = errmod.withKind(.invalid_json, std.fmt.allocPrint(alloc(), "{s} contains invalid JSON.", .{PROJECTS_FILE}) catch "projects.json contains invalid JSON.");
        return error.AidFailure;
    };
    var registry = emptyRegistry();
    switch (value) {
        .object => |obj| {
            if (obj.get("active")) |a| {
                if (a == .string) registry.active = a.string;
            }
            if (obj.get("projects")) |p| {
                if (p == .array) {
                    for (p.array.items) |item| {
                        if (item != .object) continue;
                        const o = item.object;
                        const name = if (o.get("name")) |v| (if (v == .string) v.string else continue) else continue;
                        const entry_path = if (o.get("path")) |v| (if (v == .string) v.string else continue) else continue;
                        const updated = if (o.get("updated_at")) |v| (if (v == .string) v.string else "") else "";
                        registry.projects.append(.{
                            .name = name,
                            .path = entry_path,
                            .app_id = strOpt(o, "app_id"),
                            .client_id = strOpt(o, "client_id"),
                            .issuer = strOpt(o, "issuer"),
                            .framework = strOpt(o, "framework"),
                            .updated_at = updated,
                        }) catch {};
                    }
                }
            }
        },
        else => {},
    }
    return registry;
}

fn strOpt(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    if (obj.get(key)) |v| {
        if (v == .string) return v.string;
    }
    return null;
}

pub fn load() error{AidFailure}!ProjectRegistry {
    const dir = try paths.configDir();
    return loadFrom(dir);
}

pub fn entryToJson(entry: ProjectEntry) std.json.Value {
    var obj = std.json.ObjectMap.init(alloc());
    obj.put("name", .{ .string = entry.name }) catch {};
    obj.put("path", .{ .string = entry.path }) catch {};
    if (entry.app_id) |v| obj.put("app_id", .{ .string = v }) catch {};
    if (entry.client_id) |v| obj.put("client_id", .{ .string = v }) catch {};
    if (entry.issuer) |v| obj.put("issuer", .{ .string = v }) catch {};
    if (entry.framework) |v| obj.put("framework", .{ .string = v }) catch {};
    obj.put("updated_at", .{ .string = entry.updated_at }) catch {};
    return std.json.Value{ .object = obj };
}

pub fn registryToJson(registry: ProjectRegistry) std.json.Value {
    var obj = std.json.ObjectMap.init(alloc());
    if (registry.active) |a| obj.put("active", .{ .string = a }) catch {};
    var arr = std.json.Array.init(alloc());
    for (registry.projects.items) |entry| {
        arr.append(entryToJson(entry)) catch {};
    }
    obj.put("projects", std.json.Value{ .array = arr }) catch {};
    return std.json.Value{ .object = obj };
}

pub fn saveTo(config_dir: []const u8, registry: ProjectRegistry) error{AidFailure}!void {
    try storage.writeJsonAtomic(registryPath(config_dir), registryToJson(registry), true, storage.PRIVATE_FILE_MODE);
}

pub fn save(registry: ProjectRegistry) error{AidFailure}!void {
    const dir = try paths.configDir();
    try saveTo(dir, registry);
}

pub fn canonicalString(path: []const u8) []const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fs.cwd().realpath(path, &buffer)) |real| {
        return alloc().dupe(u8, real) catch path;
    } else |_| {}
    return paths.normalizeLexically(path);
}

pub fn currentDir() ?[]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = std.process.getCwd(&buffer) catch return null;
    return alloc().dupe(u8, cwd) catch null;
}

pub fn entryFromDir(dir: []const u8, custom_name: ?[]const u8, doc: project_config.Doc) ProjectEntry {
    const abs = canonicalString(dir);
    var default_name: []const u8 = abs;
    if (project_config.strField(doc, "app_name")) |n| {
        default_name = n;
    } else {
        const slash = std.mem.lastIndexOfScalar(u8, abs, '/');
        if (slash) |i| {
            if (i + 1 < abs.len) default_name = abs[i + 1 ..];
        }
    }
    var name = default_name;
    if (custom_name) |c| {
        const trimmed = std.mem.trim(u8, c, " \t");
        if (trimmed.len != 0) name = trimmed;
    }
    return .{
        .name = name,
        .path = abs,
        .app_id = project_config.strField(doc, "app_id"),
        .client_id = project_config.strField(doc, "client_id"),
        .issuer = project_config.strField(doc, "issuer"),
        .framework = project_config.strField(doc, "framework") orelse project_config.strField(doc, "project_type"),
        .updated_at = util.nowIso8601(),
    };
}

pub fn upsert(registry: *ProjectRegistry, entry: ProjectEntry, set_active: bool) void {
    const path_key = entry.path;
    var replaced = false;
    for (registry.projects.items) |*existing| {
        if (std.mem.eql(u8, existing.path, path_key)) {
            existing.* = entry;
            replaced = true;
            break;
        }
    }
    if (!replaced) {
        registry.projects.append(entry) catch {};
    }
    if (set_active) {
        registry.active = path_key;
    }
}

/// Best-effort registration after `aid link`/`aid setup` writes `.aid.json`.
pub fn registerBestEffort(dir: []const u8, doc: project_config.Doc) void {
    const config_dir = paths.configDir() catch return;
    var registry = loadFrom(config_dir) catch emptyRegistry();
    const entry = entryFromDir(dir, null, doc);
    upsert(&registry, entry, true);
    saveTo(config_dir, registry) catch {};
}

/// Validate a registered project entry against the filesystem and active issuer.
pub fn validateEntry(entry: ProjectEntry, active_path: ?[]const u8, active_issuer: ?[]const u8) ValidatedProject {
    const active = active_path != null and std.mem.eql(u8, active_path.?, entry.path);
    var health: ProjectHealth = .ok;
    var detail: []const u8 = "Valid project link.";

    const dir_meta = std.fs.cwd().statFile(entry.path) catch null;
    const is_dir = if (dir_meta) |m| m.kind == .directory else false;
    if (!is_dir) {
        health = .missing_dir;
        detail = "Project directory no longer exists.";
    } else {
        const cfg = paths.join(entry.path, project_config.CONFIG_FILE);
        const read_result = project_config.read(cfg, project_config.CONFIG_FILE);
        if (read_result) |maybe_doc| {
            if (maybe_doc == null) {
                health = .missing_config;
                detail = std.fmt.allocPrint(alloc(), "{s} is missing. Run `aid link <app_id>` or `aid project prune`.", .{project_config.CONFIG_FILE}) catch "Missing config.";
            } else {
                const doc = maybe_doc.?;
                const has_app = project_config.strField(doc, "app_id") != null;
                if (!has_app) {
                    health = .invalid_config;
                    detail = std.fmt.allocPrint(alloc(), "{s} is missing `app_id`.", .{project_config.CONFIG_FILE}) catch "Missing app_id.";
                } else if (active_issuer != null) {
                    const doc_issuer = project_config.strField(doc, "issuer");
                    if (doc_issuer) |got| {
                        const want = active_issuer.?;
                        if (!std.mem.eql(u8, std.mem.trimRight(u8, want, "/"), std.mem.trimRight(u8, got, "/"))) {
                            return .{
                                .entry = entry,
                                .health = .issuer_mismatch,
                                .active = active,
                                .detail = std.fmt.allocPrint(alloc(), "Linked to {s}, but active issuer is {s}.", .{ got, want }) catch "Issuer mismatch.",
                            };
                        }
                    }
                }
            }
        } else |_| {
            const msg = if (errmod.last_error) |le| le.message else "unreadable";
            health = .invalid_config;
            detail = std.fmt.allocPrint(alloc(), "{s} could not be read: {s}. Repair or relink with `aid link <app_id> --force`.", .{ project_config.CONFIG_FILE, msg }) catch "Unreadable config.";
        }
    }
    return .{ .entry = entry, .health = health, .active = active, .detail = detail };
}

/// Find a registered project index by exact path, canonical path, or name.
pub fn findIndex(registry: ProjectRegistry, query: []const u8) ?usize {
    for (registry.projects.items, 0..) |p, idx| {
        if (std.mem.eql(u8, p.path, query)) return idx;
    }
    const canon = canonicalString(query);
    for (registry.projects.items, 0..) |p, idx| {
        if (std.mem.eql(u8, p.path, canon)) return idx;
    }
    for (registry.projects.items, 0..) |p, idx| {
        if (std.ascii.eqlIgnoreCase(p.name, query)) return idx;
    }
    return null;
}
