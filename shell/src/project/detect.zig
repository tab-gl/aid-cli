//! project/detect.zig — project detection. Port of
//! rust/crates/aid-core/src/project/detect.rs. Detection is intentionally
//! scoped to the current directory: v2 never walks upward or infers a project
//! from an enclosing workspace.

const std = @import("std");
const main_mod = @import("../main.zig");
const errmod = @import("../err.zig");
const storage = @import("../config/storage.zig");
const paths = @import("../config/paths.zig");

const alloc = main_mod.a;

pub const SDK_PACKAGE = "ace-id";
pub const LEGACY_SDK_PACKAGE = "ace-id-sdk";
pub const ANDROID_SDK_PACKAGE = "ace-id-sdk-android";

pub const SdkMode = enum {
    /// SDK is a build dependency installed by the package manager.
    build,
    /// SDK must be wired manually (vanilla JavaScript).
    manual,
    /// Native Android artifact installed into `libs/`.
    android,

    pub fn asStr(self: SdkMode) []const u8 {
        return switch (self) {
            .build => "build",
            .manual => "manual",
            .android => "android",
        };
    }
};

pub const Project = struct {
    kind: []const u8,
    label: []const u8,
    sdk: []const u8,
    sdk_mode: SdkMode,
    package_manager: ?[]const u8,
    /// Populated after a native SDK install.
    sdk_path: ?[]const u8 = null,
    sdk_version: ?[]const u8 = null,
};

/// Detect the project rooted at `root`.
pub fn detectProjectIn(root: []const u8) error{AidFailure}!Project {
    const package = try readPackageJson(root);
    const entries = try readDirNames(root);

    if (try isAndroidProject(root, entries)) {
        const kotlin = androidUsesKotlin(root);
        return Project{
            .kind = if (kotlin) "android-kotlin" else "android-java",
            .label = if (kotlin) "Android (Kotlin)" else "Android (Java)",
            .sdk = ANDROID_SDK_PACKAGE,
            .sdk_mode = .android,
            .package_manager = null,
        };
    }

    const dependency = struct {
        fn has(package_json: ?std.json.Value, name: []const u8) bool {
            const p = package_json orelse return false;
            if (p != .object) return false;
            return hasDependencyEntry(p.object, name);
        }
    }.has;

    const manager = detectPackageManager(entries, package);

    if (dependency(package, "next") or
        containsEntry(entries, "next.config.js") or containsEntry(entries, "next.config.mjs") or
        containsEntry(entries, "next.config.ts") or containsEntry(entries, "next.config.cjs") or
        containsEntry(entries, "next.config.mts"))
    {
        return Project{ .kind = "next", .label = "Next.js", .sdk = SDK_PACKAGE, .sdk_mode = .build, .package_manager = manager };
    }

    if (dependency(package, "vite") or
        containsEntry(entries, "vite.config.js") or containsEntry(entries, "vite.config.mjs") or
        containsEntry(entries, "vite.config.ts") or containsEntry(entries, "vite.config.cjs") or
        containsEntry(entries, "vite.config.mts"))
    {
        return Project{
            .kind = "vite",
            .label = if (dependency(package, "react")) "React + Vite" else "Vite",
            .sdk = SDK_PACKAGE,
            .sdk_mode = .build,
            .package_manager = manager,
        };
    }

    if (dependency(package, "react") or dependency(package, "react-dom") or
        (containsEntry(entries, "src") and hasReactSource(root)))
    {
        return Project{ .kind = "react", .label = "React", .sdk = SDK_PACKAGE, .sdk_mode = .build, .package_manager = manager };
    }

    return Project{ .kind = "vanilla", .label = "Vanilla JavaScript", .sdk = SDK_PACKAGE, .sdk_mode = .manual, .package_manager = manager };
}

pub fn detectProject() error{AidFailure}!Project {
    const root = projectsRoot() orelse {
        return errmod.failMsg("Could not inspect project directory.");
    };
    return detectProjectIn(root);
}

fn projectsRoot() ?[]const u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = std.process.getCwd(&buffer) catch return null;
    return alloc().dupe(u8, cwd) catch null;
}

fn containsEntry(entries: []const []const u8, name: []const u8) bool {
    for (entries) |e| {
        if (std.mem.eql(u8, e, name)) return true;
    }
    return false;
}

/// True when `package` declares `name` in any standard dependency section.
pub fn hasDependencyEntry(package: std.json.ObjectMap, name: []const u8) bool {
    for ([_][]const u8{ "dependencies", "devDependencies", "peerDependencies" }) |section| {
        const deps = package.get(section) orelse continue;
        if (deps == .object) {
            if (deps.object.get(name) != null) return true;
        }
    }
    return false;
}

fn detectPackageManager(entries: []const []const u8, package: ?std.json.Value) []const u8 {
    if (containsEntry(entries, "pnpm-lock.yaml")) return "pnpm";
    if (containsEntry(entries, "yarn.lock")) return "yarn";
    if (containsEntry(entries, "bun.lockb") or containsEntry(entries, "bun.lock")) return "bun";
    if (containsEntry(entries, "package-lock.json")) return "npm";
    if (package) |p| {
        if (p == .object) {
            if (p.object.get("packageManager")) |v| {
                if (v == .string) {
                    const at = std.mem.indexOfScalar(u8, v.string, '@') orelse v.string.len;
                    const manager = std.mem.trim(u8, v.string[0..at], " \t");
                    if (std.mem.eql(u8, manager, "pnpm") or std.mem.eql(u8, manager, "yarn") or
                        std.mem.eql(u8, manager, "bun") or std.mem.eql(u8, manager, "npm"))
                    {
                        return manager;
                    }
                    return "npm";
                }
            }
        }
    }
    return "npm";
}

fn isAndroidProject(root: []const u8, entries: []const []const u8) error{AidFailure}!bool {
    const manifest = paths.join(paths.join(paths.join(paths.join(root, "app"), "src"), "main"), "AndroidManifest.xml");
    if (try storage.exists(manifest)) return true;
    if (containsEntry(entries, "gradlew")) return true;

    for ([_][]const u8{ "settings.gradle", "settings.gradle.kts", "build.gradle", "build.gradle.kts" }) |file| {
        const content = storage.readToString(paths.join(root, file)) catch |e| {
            if (errmod.last_error != null) return e;
            continue;
        };
        if (content) |text| {
            if (std.mem.indexOf(u8, text, "com.android.application") != null or
                std.mem.indexOf(u8, text, "com.android.library") != null or
                std.mem.indexOf(u8, text, "com.android.tools.build:gradle") != null or
                includesAppModule(text))
            {
                return true;
            }
        }
    }
    return false;
}

/// Matches `include(":app")` / `include ':app'` in Gradle settings files.
fn includesAppModule(content: []const u8) bool {
    var rest = content;
    while (std.mem.indexOf(u8, rest, "include")) |index| {
        rest = rest[index + "include".len ..];
        var trimmed = std.mem.trimLeft(u8, rest, " \t\r\n");
        if (trimmed.len != 0 and trimmed[0] == '(') trimmed = std.mem.trimLeft(u8, trimmed[1..], " \t\r\n");
        if (std.mem.startsWith(u8, trimmed, "':app") or std.mem.startsWith(u8, trimmed, "\":app")) return true;
    }
    return false;
}

fn androidUsesKotlin(root: []const u8) bool {
    var found_java = false;
    var found_kotlin = false;
    walkSources(paths.join(paths.join(paths.join(root, "app"), "src"), "main"), &found_java, &found_kotlin);
    if (!(found_java and found_kotlin)) {
        walkSources(paths.join(paths.join(root, "src"), "main"), &found_java, &found_kotlin);
    }
    // v1 prefers Kotlin when both are present.
    return found_kotlin or !found_java;
}

fn walkSources(dir: []const u8, found_java: *bool, found_kotlin: *bool) void {
    if (found_java.* and found_kotlin.*) return;
    var d = std.fs.cwd().openDir(dir, .{ .iterate = true }) catch return;
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |entry| {
        const name = entry.name;
        switch (entry.kind) {
            .directory => {
                if (std.mem.eql(u8, name, "build") or std.mem.eql(u8, name, ".gradle") or
                    std.mem.eql(u8, name, ".git") or std.mem.eql(u8, name, "node_modules") or
                    std.mem.eql(u8, name, ".idea"))
                {
                    continue;
                }
                walkSources(paths.join(dir, name), found_java, found_kotlin);
            },
            .file => {
                if (std.mem.endsWith(u8, name, ".java")) found_java.* = true;
                if (std.mem.endsWith(u8, name, ".kt") or std.mem.endsWith(u8, name, ".kts")) found_kotlin.* = true;
            },
            else => {},
        }
        if (found_java.* and found_kotlin.*) return;
    }
}

fn hasReactSource(root: []const u8) bool {
    for ([_][]const u8{ "src/App.jsx", "src/App.tsx", "src/main.jsx", "src/main.tsx" }) |file| {
        const stat = std.fs.cwd().statFile(paths.join(root, file)) catch continue;
        if (stat.kind == .file) return true;
    }
    return false;
}

fn readDirNames(root: []const u8) error{AidFailure}![]const []const u8 {
    var names = std.ArrayList([]const u8).init(alloc());
    var d = std.fs.cwd().openDir(root, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return names.items,
        error.NotDir => return names.items,
        else => {
            return errmod.failMsg(std.fmt.allocPrint(alloc(), "Could not inspect project directory: {s}", .{@errorName(e)}) catch "Could not inspect project directory.");
        },
    };
    defer d.close();
    var it = d.iterate();
    while (it.next() catch null) |entry| {
        names.append(alloc().dupe(u8, entry.name) catch continue) catch {};
    }
    return names.items;
}

/// Read and validate `package.json`, returning null when it is absent.
pub fn readPackageJson(root: []const u8) error{AidFailure}!?std.json.Value {
    const file = paths.join(root, "package.json");
    const raw = try storage.readToString(file);
    const text = raw orelse return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, alloc(), text, .{}) catch {
        return errmod.failMsg("package.json contains invalid JSON. Fix it before running setup.");
    };
    if (value != .object) {
        return errmod.failMsg("package.json must contain a JSON object.");
    }
    for ([_][]const u8{ "dependencies", "devDependencies", "peerDependencies" }) |key| {
        if (value.object.get(key)) |section| {
            if (section != .object) {
                return errmod.failMsg(std.fmt.allocPrint(alloc(), "package.json field \"{s}\" must be an object.", .{key}) catch "Invalid package.json section.");
            }
        }
    }
    return value;
}

/// Declared version of `name` in any dependency section.
pub fn declaredDependencyVersion(root: []const u8, name: []const u8) ?[]const u8 {
    const package = (readPackageJson(root) catch return null) orelse return null;
    for ([_][]const u8{ "dependencies", "devDependencies", "peerDependencies" }) |section| {
        if (package.object.get(section)) |deps| {
            if (deps == .object) {
                if (deps.object.get(name)) |version| {
                    if (version == .string) return version.string;
                }
            }
        }
    }
    return null;
}

/// Version of the SDK installed under `node_modules`, rejecting any package
/// name that attempts path traversal outside `node_modules`.
pub fn installedSdkVersion(root: []const u8, sdk: []const u8) ?[]const u8 {
    if (sdk.len == 0 or std.mem.indexOfScalar(u8, sdk, '\\') != null) return null;
    var segments = std.ArrayList([]const u8).init(alloc());
    var it = std.mem.splitScalar(u8, sdk, '/');
    while (it.next()) |seg| segments.append(seg) catch {};
    if (segments.items.len == 0 or segments.items.len > 2) return null;
    for (segments.items) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return null;
    }
    var path = paths.join(root, "node_modules");
    for (segments.items) |seg| {
        path = paths.join(path, seg);
    }
    path = paths.join(path, "package.json");
    const node_modules = paths.join(root, "node_modules");
    const safe = paths.ensureWithin(node_modules, path) catch return null;
    const raw = (storage.readToStringChecked(safe) catch return null) orelse return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, alloc(), raw, .{}) catch return null;
    if (value != .object) return null;
    if (value.object.get("version")) |v| {
        if (v == .string) return v.string;
    }
    return null;
}

/// Project name used as the default application name.
pub fn projectName(root: []const u8) []const u8 {
    if (readPackageJson(root) catch null) |package| {
        if (package == .object) {
            if (package.object.get("name")) |v| {
                if (v == .string) {
                    const trimmed = std.mem.trim(u8, v.string, " \t");
                    if (trimmed.len != 0) return trimmed;
                }
            }
        }
    }
    const slash = std.mem.lastIndexOfScalar(u8, root, '/');
    if (slash) |i| {
        if (i + 1 < root.len) return root[i + 1 ..];
    }
    if (root.len != 0) return root;
    return "Ace ID App";
}

// ---- tests ------------------------------------------------------------------

test "detects next project from dependency" {
    const tmp = "/tmp/aidc-detect-next-test";
    std.fs.cwd().makePath(tmp) catch {};
    try writeFile(std.fmt.allocPrint(alloc(), "{s}/package.json", .{tmp}) catch return error.SkipZigTest, "{\"name\":\"my-app\",\"dependencies\":{\"next\":\"14.0.0\"}}");
    try writeFile(std.fmt.allocPrint(alloc(), "{s}/pnpm-lock.yaml", .{tmp}) catch return error.SkipZigTest, "");
    const project = try detectProjectIn(tmp);
    try std.testing.expectEqualStrings("next", project.kind);
    try std.testing.expectEqualStrings("Next.js", project.label);
    try std.testing.expectEqualStrings("pnpm", project.package_manager.?);
    try std.testing.expectEqualStrings(SDK_PACKAGE, project.sdk);
}

test "falls back to vanilla" {
    const tmp = "/tmp/aidc-detect-vanilla-test";
    std.fs.cwd().makePath(tmp) catch {};
    const project = try detectProjectIn(tmp);
    try std.testing.expectEqualStrings("vanilla", project.kind);
    try std.testing.expectEqual(SdkMode.manual, project.sdk_mode);
}

fn writeFile(path: []const u8, content: []const u8) !void {
    const file = try std.fs.cwd().createFile(path, .{});
    defer file.close();
    try file.writeAll(content);
}
