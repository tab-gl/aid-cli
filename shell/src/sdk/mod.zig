//! sdk/mod.zig — SDK inspection, version compatibility, checksum verification.
//! Port of rust/crates/aid-core/src/sdk/{mod,semver,verify}.rs and the pure
//! helpers of sdk/install.rs (package command builders, bounded subprocess).

const std = @import("std");
const builtin = @import("builtin");
const main_mod = @import("../main.zig");
const errmod = @import("../err.zig");
const paths = @import("../config/paths.zig");
const project_config = @import("../config/project_config.zig");
const util = @import("../util.zig");
const detect = @import("../project/detect.zig");

const alloc = main_mod.a;
const SdkMode = detect.SdkMode;

pub const ANDROID_SDK_REPO = "tab-gl/aid-sdk";
pub const ANDROID_SDK_RELEASE = "1.1";
pub const ANDROID_SDK_ASSET = "library-release.aar";
pub const ANDROID_SDK_DIR = "libs";

/// Pinned SHA-256 of the Android SDK release artifact (kept identical to v1).
pub const ANDROID_SDK_SHA256 = "8fde79fd7690f6b09c1198fec08ff160f5ecaf54301f14b88c4f43de90ebdba2";

pub const SDK_INSTALL_TIMEOUT_ENV = "AIDC_SDK_INSTALL_TIMEOUT_MS";
pub const DEFAULT_SDK_INSTALL_TIMEOUT_MS: i64 = 300 * 1000;

pub const STATUS_INSTALLED = "installed";
pub const STATUS_SKIPPED = "skipped";
pub const STATUS_NOT_APPLICABLE = "not applicable";
pub const STATUS_ALREADY_INSTALLED = "already installed";
pub const STATUS_INSTALL_FAILED = "install failed";

/// Structured SDK inspection report matching `aid sdk status --json`.
pub const SdkStatus = struct {
    schema_version: u32,
    project_type: []const u8,
    sdk: []const u8,
    sdk_mode: []const u8,
    package_manager: ?[]const u8,
    declared_version: ?[]const u8,
    installed_version: ?[]const u8,
    pinned_version: ?[]const u8,
    compatible: ?bool,
    legacy_sdk_detected: bool,
    artifact_path: ?[]const u8,
    artifact_verified: ?bool,
    issues: []const []const u8,
};

pub fn statusToJson(status: SdkStatus) std.json.Value {
    var obj = std.json.ObjectMap.init(alloc());
    obj.put("schema_version", .{ .integer = @intCast(status.schema_version) }) catch {};
    obj.put("project_type", .{ .string = status.project_type }) catch {};
    obj.put("sdk", .{ .string = status.sdk }) catch {};
    obj.put("sdk_mode", .{ .string = status.sdk_mode }) catch {};
    obj.put("package_manager", optStr(status.package_manager)) catch {};
    obj.put("declared_version", optStr(status.declared_version)) catch {};
    obj.put("installed_version", optStr(status.installed_version)) catch {};
    // pinned_version is skip_serializing_if none.
    if (status.pinned_version) |p| obj.put("pinned_version", .{ .string = p }) catch {};
    obj.put("compatible", optBool(status.compatible)) catch {};
    obj.put("legacy_sdk_detected", .{ .bool = status.legacy_sdk_detected }) catch {};
    obj.put("artifact_path", optStr(status.artifact_path)) catch {};
    obj.put("artifact_verified", optBool(status.artifact_verified)) catch {};
    var issues = std.json.Array.init(alloc());
    for (status.issues) |issue| issues.append(.{ .string = issue }) catch {};
    obj.put("issues", std.json.Value{ .array = issues }) catch {};
    return std.json.Value{ .object = obj };
}

fn optStr(value: ?[]const u8) std.json.Value {
    if (value) |v| return .{ .string = v };
    return .null;
}

fn optBool(value: ?bool) std.json.Value {
    if (value) |v| return .{ .bool = v };
    return .null;
}

/// Validate a project SDK version string (`1.1`, `0.2.5`, `1.2.3-rc.1`, etc.).
pub fn validateVersion(raw: []const u8) error{AidFailure}![]const u8 {
    const trimmed_full = std.mem.trim(u8, raw, " \t");
    const trimmed = if (std.mem.startsWith(u8, trimmed_full, "v")) trimmed_full[1..] else trimmed_full;
    if (trimmed.len == 0 or trimmed.len > 64) {
        errmod.last_error = errmod.withKind(.sdk_error, std.fmt.allocPrint(alloc(), "Invalid SDK version `{s}`.", .{raw}) catch "Invalid SDK version.");
        return error.AidFailure;
    }
    var valid_chars = true;
    for (trimmed) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '-' and ch != '+') valid_chars = false;
    }
    const starts_digit = trimmed.len != 0 and std.ascii.isDigit(trimmed[0]);
    const has_dot = std.mem.indexOfScalar(u8, trimmed, '.') != null;
    if (!valid_chars or !starts_digit or !has_dot or std.mem.indexOf(u8, trimmed, "..") != null) {
        errmod.last_error = errmod.withKind(.sdk_error, std.fmt.allocPrint(alloc(), "Invalid SDK version `{s}`. Expected a version such as 0.2.5 or 1.1.", .{raw}) catch "Invalid SDK version.");
        return error.AidFailure;
    }
    return trimmed;
}

// ---- semver (sdk/semver.rs) -------------------------------------------------

const CoreVersion = struct { major: u64, minor: u64, patch: u64 };

const Parsed = struct { core: CoreVersion, is_prerelease: bool };

fn parseCore(raw: []const u8) ?Parsed {
    var trimmed = std.mem.trim(u8, raw, " \t");
    if (std.mem.startsWith(u8, trimmed, "v")) trimmed = trimmed[1..];
    const without_build = if (std.mem.indexOfScalar(u8, trimmed, '+')) |plus| trimmed[0..plus] else trimmed;
    var is_prerelease = false;
    var core = without_build;
    if (std.mem.indexOfScalar(u8, without_build, '-')) |dash| {
        const pre = without_build[dash + 1 ..];
        if (pre.len == 0) return null;
        core = without_build[0..dash];
        is_prerelease = true;
    }
    var parts = std.mem.splitScalar(u8, core, '.');
    const major = std.fmt.parseInt(u64, parts.next() orelse return null, 10) catch return null;
    const minor = std.fmt.parseInt(u64, parts.next() orelse return null, 10) catch return null;
    const patch = std.fmt.parseInt(u64, parts.next() orelse return null, 10) catch return null;
    if (parts.next() != null) return null;
    return .{ .core = .{ .major = major, .minor = minor, .patch = patch }, .is_prerelease = is_prerelease };
}

fn parsePlain(raw: []const u8) ?CoreVersion {
    const parsed = parseCore(raw) orelse return null;
    if (parsed.is_prerelease) return null;
    return parsed.core;
}

fn versionEql(a: CoreVersion, b: CoreVersion) bool {
    return a.major == b.major and a.minor == b.minor and a.patch == b.patch;
}

fn versionGt(a: CoreVersion, b: CoreVersion) bool {
    if (a.major != b.major) return a.major > b.major;
    if (a.minor != b.minor) return a.minor > b.minor;
    return a.patch > b.patch;
}

/// Check whether `version` satisfies a single npm-style semver comparator.
/// Returns null when the comparator or version is outside the supported subset.
pub fn rangeCompatibility(range: []const u8, version: []const u8) ?bool {
    const trimmed = std.mem.trim(u8, range, " \t");
    if (trimmed.len == 0) return null;
    if (std.mem.eql(u8, trimmed, "*") or std.ascii.eqlIgnoreCase(trimmed, "latest")) return true;

    const parsed_version = parseCore(version) orelse return null;
    const actual = parsed_version.core;
    const actual_pre = parsed_version.is_prerelease;

    if (std.mem.startsWith(u8, trimmed, ">=")) {
        const expected = parsePlain(trimmed[2..]) orelse return null;
        return versionGt(actual, expected) or (versionEql(actual, expected) and !actual_pre);
    }
    if (std.mem.startsWith(u8, trimmed, "<=")) {
        const expected = parsePlain(trimmed[2..]) orelse return null;
        return !versionGt(actual, expected);
    }
    if (std.mem.startsWith(u8, trimmed, ">") and !std.mem.startsWith(u8, trimmed, ">=")) {
        const expected = parsePlain(trimmed[1..]) orelse return null;
        return versionGt(actual, expected);
    }
    if (std.mem.startsWith(u8, trimmed, "<") and !std.mem.startsWith(u8, trimmed, "<=")) {
        const expected = parsePlain(trimmed[1..]) orelse return null;
        return versionGt(expected, actual) or (versionEql(actual, expected) and actual_pre);
    }
    if (std.mem.startsWith(u8, trimmed, "^")) {
        const expected = parsePlain(trimmed[1..]) orelse return null;
        const above_floor = versionGt(actual, expected) or (versionEql(actual, expected) and !actual_pre);
        const below_ceiling = if (expected.major > 0)
            actual.major == expected.major
        else if (expected.minor > 0)
            actual.major == 0 and actual.minor == expected.minor
        else
            versionEql(actual, expected) and !actual_pre;
        return above_floor and below_ceiling;
    }
    if (std.mem.startsWith(u8, trimmed, "~")) {
        const expected = parsePlain(trimmed[1..]) orelse return null;
        const above_floor = versionGt(actual, expected) or (versionEql(actual, expected) and !actual_pre);
        return above_floor and actual.major == expected.major and actual.minor == expected.minor;
    }

    const exact_raw = if (std.mem.startsWith(u8, trimmed, "=")) trimmed[1..] else trimmed;
    const exact = parseCore(exact_raw) orelse return null;
    if (exact.is_prerelease or actual_pre) {
        const left = std.mem.trim(u8, exact_raw, " \t");
        const left_stripped = if (std.mem.startsWith(u8, left, "v")) left[1..] else left;
        const right = std.mem.trim(u8, version, " \t");
        const right_stripped = if (std.mem.startsWith(u8, right, "v")) right[1..] else right;
        return std.mem.eql(u8, left_stripped, right_stripped);
    }
    return versionEql(actual, exact.core);
}

// ---- checksums (sdk/verify.rs) ----------------------------------------------

fn toHex(bytes: []const u8) []const u8 {
    var out = std.ArrayList(u8).init(alloc());
    for (bytes) |b| out.writer().print("{x:0>2}", .{b}) catch {};
    return out.items;
}

pub fn sha256Bytes(bytes: []const u8) []const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return toHex(&digest);
}

/// Stream a file through SHA-256 so large artifacts stay memory-light.
pub fn sha256File(path: []const u8) error{AidFailure}![]const u8 {
    const file = std.fs.cwd().openFile(path, .{}) catch |e| {
        errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not read {s}: {s}", .{ path, @errorName(e) }) catch "Could not read file.");
        return error.AidFailure;
    };
    defer file.close();
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    while (true) {
        const read = file.read(&buffer) catch |e| {
            errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Could not read {s}: {s}", .{ path, @errorName(e) }) catch "Could not read file.");
            return error.AidFailure;
        };
        if (read == 0) break;
        hasher.update(buffer[0..read]);
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return toHex(&digest);
}

/// True when the file's digest matches the pinned Android SDK digest.
pub fn verifyAndroidArtifact(path: []const u8) error{AidFailure}!bool {
    return std.mem.eql(u8, try sha256File(path), ANDROID_SDK_SHA256);
}

// ---- package commands (sdk/install.rs pure helpers) --------------------------

pub const PackageCommand = struct { exe: []const u8, args: []const []const u8 };

pub fn packageInstallCommand(manager: []const u8, package: []const u8) PackageCommand {
    if (std.mem.eql(u8, manager, "pnpm")) return .{ .exe = "pnpm", .args = &.{ "add", package } };
    if (std.mem.eql(u8, manager, "yarn")) return .{ .exe = "yarn", .args = &.{ "add", package } };
    if (std.mem.eql(u8, manager, "bun")) return .{ .exe = "bun", .args = &.{ "add", package } };
    return .{ .exe = "npm", .args = &.{ "install", package } };
}

pub fn packageInstallVersionCommand(manager: []const u8, package: []const u8, version: []const u8) PackageCommand {
    const spec = std.fmt.allocPrint(alloc(), "{s}@{s}", .{ package, version }) catch package;
    if (std.mem.eql(u8, manager, "pnpm")) return .{ .exe = "pnpm", .args = &.{ "add", "--save-exact", spec } };
    if (std.mem.eql(u8, manager, "yarn")) return .{ .exe = "yarn", .args = &.{ "add", "--exact", spec } };
    if (std.mem.eql(u8, manager, "bun")) return .{ .exe = "bun", .args = &.{ "add", "--exact", spec } };
    return .{ .exe = "npm", .args = &.{ "install", "--save-exact", spec } };
}

pub fn packageUpgradeCommand(manager: []const u8, package: []const u8) PackageCommand {
    if (std.mem.eql(u8, manager, "pnpm")) return .{ .exe = "pnpm", .args = &.{ "up", package } };
    if (std.mem.eql(u8, manager, "yarn")) return .{ .exe = "yarn", .args = &.{ "up", package } };
    if (std.mem.eql(u8, manager, "bun")) return .{ .exe = "bun", .args = &.{ "update", package } };
    const spec = std.fmt.allocPrint(alloc(), "{s}@latest", .{package}) catch package;
    return .{ .exe = "npm", .args = &.{ "install", spec } };
}

pub fn packageRestoreCommand(manager: []const u8) PackageCommand {
    const bin = if (std.mem.eql(u8, manager, "pnpm") or std.mem.eql(u8, manager, "yarn") or std.mem.eql(u8, manager, "bun"))
        manager
    else
        "npm";
    return .{ .exe = bin, .args = &.{"install"} };
}

pub fn sdkInstallTimeoutMs() i64 {
    const raw = std.process.getEnvVarOwned(alloc(), SDK_INSTALL_TIMEOUT_ENV) catch return DEFAULT_SDK_INSTALL_TIMEOUT_MS;
    const parsed = std.fmt.parseInt(i64, std.mem.trim(u8, raw, " \t"), 10) catch return DEFAULT_SDK_INSTALL_TIMEOUT_MS;
    if (parsed <= 0) return DEFAULT_SDK_INSTALL_TIMEOUT_MS;
    return parsed;
}

/// Run a package-manager subcommand inside `root` with the SDK install timeout
/// and bounded output capture. Port of install::run_package_command.
pub fn runPackageCommand(root: []const u8, command: PackageCommand) error{AidFailure, OutOfMemory}!void {
    var child = std.process.Child.init(try argvFor(command), alloc());
    child.cwd = root;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    // Own process group so the timeout can reach grandchildren (Rust
    // CommandExt::process_group(0) parity). Windows has no process groups.
    if (builtin.os.tag != .windows) {
        child.pgid = 0;
    }

    child.spawn() catch |e| {
        return errmod.failMsg(std.fmt.allocPrint(alloc(), "Could not run {s}: {s}", .{ command.exe, @errorName(e) }) catch "Could not run package manager.");
    };

    const timeout_ms = sdkInstallTimeoutMs();
    const deadline = std.time.milliTimestamp() + timeout_ms;

    // Drain the pipes concurrently (the child can block on a full pipe
    // otherwise) and wait on a helper thread so the main thread can enforce
    // the deadline and kill the child, like Rust's run_bounded.
    const Drain = struct {
        var captured_stdout: []const u8 = "";
        var captured_stderr: []const u8 = "";
        var done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
        var code: ?u8 = null;
        var wait_failed: bool = false;
        var out_done = std.atomic.Value(bool).init(false);
        var err_done = std.atomic.Value(bool).init(false);
        // Rust parity: keep at most MAX_INSTALL_OUTPUT bytes from each stream;
        // everything past the cap is drained and dropped so a chatty process
        // can neither exhaust memory nor block on a full pipe.
        fn readBounded(pipe: std.fs.File, keep: *[]const u8) void {
            var kept = std.ArrayList(u8).init(alloc());
            var chunk: [8192]u8 = undefined;
            while (true) {
                const n = pipe.read(&chunk) catch break;
                if (n == 0) break;
                const room = 64 * 1024 - @min(kept.items.len, 64 * 1024);
                if (room > 0) kept.appendSlice(chunk[0..@min(n, room)]) catch break;
            }
            keep.* = kept.items;
        }
        fn readStdout(pipe: std.fs.File) void {
            readBounded(pipe, &captured_stdout);
            out_done.store(true, .release);
        }
        fn readStderr(pipe: std.fs.File) void {
            readBounded(pipe, &captured_stderr);
            err_done.store(true, .release);
        }
        fn run(c: *std.process.Child) void {
            const term_result = c.wait() catch {
                wait_failed = true;
                done.store(true, .release);
                return;
            };
            switch (term_result) {
                .Exited => |exit_code| code = exit_code,
                else => code = 1,
            }
            done.store(true, .release);
        }
    };
    const stderr_thread = std.Thread.spawn(.{}, Drain.readStderr, .{child.stderr.?}) catch null;
    const stdout_thread = std.Thread.spawn(.{}, Drain.readStdout, .{child.stdout.?}) catch null;
    var waiter = std.Thread.spawn(.{}, Drain.run, .{&child}) catch null;

    var timed_out = false;
    if (waiter != null) {
        while (!Drain.done.load(.acquire)) {
            if (std.time.milliTimestamp() > deadline) {
                timed_out = true;
                break;
            }
            std.time.sleep(50 * std.time.ns_per_ms);
        }
        if (timed_out) {
            // SIGKILL the whole group (-pid), matching Rust terminate_tree.
            if (builtin.os.tag != .windows) {
                std.posix.kill(-@as(i32, @intCast(child.id)), std.posix.SIG.KILL) catch {};
            }
            _ = child.kill() catch {};
        }
        waiter.?.join();
    } else {
        Drain.run(&child);
    }
    if (timed_out) {
        // The group is dead; skip the stream joins (bounded by SIGKILL anyway)
        // and report the timeout like Rust's RunError::TimedOut path.
        return errmod.failMsg(std.fmt.allocPrint(alloc(), "{s} did not finish within {s}s and was stopped.", .{ command.exe, util.jsSeconds(@intCast(timeout_ms)) }) catch "Package manager timed out.");
    }
    // Rust collect_stream grace: a grandchild may keep the pipes open after
    // the child exits; wait at most 2 s, then abandon the readers.
    graceJoin(stdout_thread, &Drain.out_done);
    graceJoin(stderr_thread, &Drain.err_done);

    if (Drain.wait_failed or Drain.code == null) {
        return errmod.failMsg(std.fmt.allocPrint(alloc(), "Could not run {s}.", .{command.exe}) catch "Could not run package manager.");
    }
    if (Drain.code.? != 0) {
        return errmod.failMsg(std.fmt.allocPrint(alloc(), "{s} exited with status {d}", .{ command.exe, Drain.code.? }) catch "Package manager failed.");
    }

    const trimmed_err = std.mem.trim(u8, Drain.captured_stderr, " \t\r\n");
    const trimmed_out = std.mem.trim(u8, Drain.captured_stdout, " \t\r\n");
    if (trimmed_out.len != 0) termStdout(trimmed_out);
    if (trimmed_err.len != 0) termStderr(trimmed_err);
}

fn argvFor(command: PackageCommand) ![]const []const u8 {
    var argv = std.ArrayList([]const u8).init(alloc());
    try argv.append(command.exe);
    for (command.args) |arg| try argv.append(arg);
    return argv.items;
}

/// Wait up to 2 s for a stream reader to finish; join only when it does.
/// (Rust recv_timeout(STREAM_GRACE) parity — a wedged grandchild must not
/// block the CLI past the child's exit.)
fn graceJoin(t: ?std.Thread, flag: *const std.atomic.Value(bool)) void {
    const thread = t orelse return;
    var waited: usize = 0;
    while (waited < 40) : (waited += 1) {
        if (flag.load(.acquire)) {
            thread.join();
            return;
        }
        std.time.sleep(50 * std.time.ns_per_ms);
    }
}

fn termStdout(text: []const u8) void {
    const term = @import("../term.zig");
    term.flushAll();
    std.io.getStdOut().writeAll(text) catch {};
    std.io.getStdOut().writeAll("\n") catch {};
}

fn termStderr(text: []const u8) void {
    const term = @import("../term.zig");
    term.flushAll();
    std.io.getStdErr().writeAll(text) catch {};
    std.io.getStdErr().writeAll("\n") catch {};
}

// ---- inspect_status (sdk/mod.rs) --------------------------------------------

pub fn emptyStatus() SdkStatus {
    return .{
        .schema_version = 1,
        .project_type = "",
        .sdk = "",
        .sdk_mode = "",
        .package_manager = null,
        .declared_version = null,
        .installed_version = null,
        .pinned_version = null,
        .compatible = null,
        .legacy_sdk_detected = false,
        .artifact_path = null,
        .artifact_verified = null,
        .issues = &.{},
    };
}

/// Inspect SDK state for the project at `root` without modifying any files.
pub fn inspectStatus(root: []const u8) error{AidFailure}!SdkStatus {
    const detected = try detect.detectProjectIn(root);
    const config = try project_config.read(paths.join(root, project_config.CONFIG_FILE), project_config.CONFIG_FILE);
    var issues = std.ArrayList([]const u8).init(alloc());

    const pinned_version: ?[]const u8 = blk: {
        const doc = config orelse break :blk null;
        const raw = project_config.strField(doc, "sdk_pin") orelse break :blk null;
        break :blk raw;
    };
    const legacy_in_config = blk: {
        const doc = config orelse break :blk false;
        if (doc.get("sdk")) |v| {
            if (v == .string) break :blk std.mem.eql(u8, v.string, detect.LEGACY_SDK_PACKAGE);
        }
        break :blk false;
    };

    switch (detected.sdk_mode) {
        .build => {
            const legacy_in_pkg = declaredDependencyVersion(root, detect.LEGACY_SDK_PACKAGE) != null;
            const legacy_sdk_detected = legacy_in_pkg or legacy_in_config;
            if (legacy_sdk_detected) {
                issues.append(std.fmt.allocPrint(alloc(), "Legacy package `{s}` was renamed to `{s}`. Run `aid migrate` or reinstall `{s}`.", .{ detect.LEGACY_SDK_PACKAGE, detect.SDK_PACKAGE, detect.SDK_PACKAGE }) catch "") catch {};
            }
            const declared_version = declaredDependencyVersion(root, detected.sdk);
            const installed_version = installedSdkVersion(root, detected.sdk);
            const compatible: ?bool = blk: {
                if (declared_version != null and installed_version != null) {
                    break :blk rangeCompatibility(declared_version.?, installed_version.?);
                }
                break :blk null;
            };

            if (declared_version == null) {
                issues.append(std.fmt.allocPrint(alloc(), "{s} is not listed in package.json.", .{detected.sdk}) catch "") catch {};
            } else if (installed_version == null) {
                issues.append(std.fmt.allocPrint(alloc(), "{s} is listed in package.json, but not installed in node_modules.", .{detected.sdk}) catch "") catch {};
            } else {
                if (compatible == false) {
                    issues.append(std.fmt.allocPrint(alloc(), "Installed {s} ({s}) does not match package.json ({s}).", .{ detected.sdk, installed_version.?, declared_version.? }) catch "") catch {};
                }
                if (pinned_version != null and !std.mem.eql(u8, pinned_version.?, installed_version.?)) {
                    issues.append(std.fmt.allocPrint(alloc(), "SDK is pinned to {s} in .aid.json, but {s} is installed.", .{ pinned_version.?, installed_version.? }) catch "") catch {};
                }
                if (config) |doc| {
                    if (project_config.strField(doc, "sdk_version")) |configured| {
                        if (!std.mem.eql(u8, configured, installed_version.?)) {
                            issues.append(std.fmt.allocPrint(alloc(), ".aid.json records sdk_version {s}, but {s} is installed.", .{ configured, installed_version.? }) catch "") catch {};
                        }
                    }
                }
            }

            return SdkStatus{
                .schema_version = 1,
                .project_type = detected.kind,
                .sdk = detected.sdk,
                .sdk_mode = "build",
                .package_manager = detected.package_manager,
                .declared_version = declared_version,
                .installed_version = installed_version,
                .pinned_version = pinned_version,
                .compatible = compatible,
                .legacy_sdk_detected = legacy_sdk_detected,
                .artifact_path = null,
                .artifact_verified = null,
                .issues = issues.items,
            };
        },
        .android => {
            const rel_path = blk: {
                if (config) |doc| {
                    if (project_config.strField(doc, "sdk_path")) |p| break :blk p;
                }
                break :blk std.fmt.allocPrint(alloc(), "libs/{s}", .{ANDROID_SDK_ASSET}) catch "";
            };
            var artifact_verified: ?bool = null;
            var installed_version: ?[]const u8 = null;

            if (paths.ensureWithin(root, rel_path)) |target| {
                var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
                if (std.fs.cwd().readLink(target, &link_buffer)) |_| {
                    issues.append(std.fmt.allocPrint(alloc(), "Android SDK artifact at {s} is a symlink or not a regular file.", .{rel_path}) catch "") catch {};
                    artifact_verified = false;
                } else |_| {
                    const stat = std.fs.cwd().statFile(target) catch |e| blk2: {
                        if (e == error.FileNotFound) {
                            issues.append(std.fmt.allocPrint(alloc(), "Android SDK artifact is missing at {s}.", .{rel_path}) catch "") catch {};
                        } else {
                            issues.append(std.fmt.allocPrint(alloc(), "Could not inspect Android SDK artifact: {s}.", .{@errorName(e)}) catch "") catch {};
                        }
                        break :blk2 null;
                    };
                    if (stat) |meta| {
                        if (meta.kind != .file) {
                            issues.append(std.fmt.allocPrint(alloc(), "Android SDK artifact at {s} is a symlink or not a regular file.", .{rel_path}) catch "") catch {};
                            artifact_verified = false;
                        } else if (verifyAndroidArtifact(target)) |verified| {
                            if (verified) {
                                artifact_verified = true;
                                installed_version = ANDROID_SDK_RELEASE;
                            } else {
                                issues.append(std.fmt.allocPrint(alloc(), "Android SDK artifact at {s} does not match the pinned {s} checksum.", .{ rel_path, ANDROID_SDK_RELEASE }) catch "") catch {};
                                artifact_verified = false;
                            }
                        } else |_| {
                            issues.append(std.fmt.allocPrint(alloc(), "Could not read Android SDK artifact.", .{}) catch "") catch {};
                            artifact_verified = false;
                        }
                    } else {
                        artifact_verified = false;
                    }
                }
            } else |_| {
                issues.append(std.fmt.allocPrint(alloc(), "Configured sdk_path `{s}` escapes the project directory.", .{rel_path}) catch "") catch {};
                artifact_verified = false;
            }

            if (pinned_version != null and !std.mem.eql(u8, pinned_version.?, ANDROID_SDK_RELEASE)) {
                issues.append(std.fmt.allocPrint(alloc(), "Android SDK is pinned to {s}, but only {s} has a verified SHA-256 checksum.", .{ pinned_version.?, ANDROID_SDK_RELEASE }) catch "") catch {};
            }
            return SdkStatus{
                .schema_version = 1,
                .project_type = detected.kind,
                .sdk = detected.sdk,
                .sdk_mode = "android",
                .package_manager = null,
                .declared_version = ANDROID_SDK_RELEASE,
                .installed_version = installed_version,
                .pinned_version = pinned_version,
                .compatible = artifact_verified,
                .legacy_sdk_detected = false,
                .artifact_path = rel_path,
                .artifact_verified = artifact_verified,
                .issues = issues.items,
            };
        },
        .manual => {
            return SdkStatus{
                .schema_version = 1,
                .project_type = detected.kind,
                .sdk = detected.sdk,
                .sdk_mode = "manual",
                .package_manager = null,
                .declared_version = null,
                .installed_version = null,
                .pinned_version = pinned_version,
                .compatible = null,
                .legacy_sdk_detected = legacy_in_config,
                .artifact_path = null,
                .artifact_verified = null,
                .issues = issues.items,
            };
        },
    }
}

fn declaredDependencyVersion(root: []const u8, name: []const u8) ?[]const u8 {
    return detect.declaredDependencyVersion(root, name);
}

fn installedSdkVersion(root: []const u8, sdk: []const u8) ?[]const u8 {
    return detect.installedSdkVersion(root, sdk);
}

pub fn hasDependency(root: []const u8, name: []const u8) bool {
    const package = (detect.readPackageJson(root) catch return false) orelse return false;
    return detect.hasDependencyEntry(package.object, name);
}

// ---- tests ------------------------------------------------------------------

test "semver caret bounds" {
    try std.testing.expectEqual(@as(?bool, true), rangeCompatibility("^1.2.3", "1.2.3"));
    try std.testing.expectEqual(@as(?bool, true), rangeCompatibility("^1.2.3", "1.9.0"));
    try std.testing.expectEqual(@as(?bool, false), rangeCompatibility("^1.2.3", "1.2.2"));
    try std.testing.expectEqual(@as(?bool, false), rangeCompatibility("^1.2.3", "2.0.0"));
    try std.testing.expectEqual(@as(?bool, true), rangeCompatibility("^0.2.3", "0.2.5"));
    try std.testing.expectEqual(@as(?bool, false), rangeCompatibility("^0.2.3", "0.3.0"));
    try std.testing.expectEqual(@as(?bool, true), rangeCompatibility("^0.0.3", "0.0.3"));
    try std.testing.expectEqual(@as(?bool, false), rangeCompatibility("^0.0.3", "0.0.4"));
}

test "semver tilde bounds" {
    try std.testing.expectEqual(@as(?bool, true), rangeCompatibility("~1.2.3", "1.2.9"));
    try std.testing.expectEqual(@as(?bool, false), rangeCompatibility("~1.2.3", "1.3.0"));
    try std.testing.expectEqual(@as(?bool, false), rangeCompatibility("~1.2.3", "1.2.0"));
}

test "semver comparators and wildcards" {
    try std.testing.expectEqual(@as(?bool, true), rangeCompatibility(">=1.2.0", "2.0.0"));
    try std.testing.expectEqual(@as(?bool, false), rangeCompatibility(">=1.2.0", "1.2.0-rc.1"));
    try std.testing.expectEqual(@as(?bool, false), rangeCompatibility(">1.2.0", "1.2.0"));
    try std.testing.expectEqual(@as(?bool, true), rangeCompatibility("<=1.2.0", "1.2.0-rc.1"));
    try std.testing.expectEqual(@as(?bool, true), rangeCompatibility("*", "3.4.5"));
    try std.testing.expectEqual(@as(?bool, true), rangeCompatibility("latest", "3.4.5"));
    try std.testing.expectEqual(@as(?bool, false), rangeCompatibility("1.2.3", "1.2.4"));
}

test "unsupported ranges return null" {
    try std.testing.expectEqual(@as(?bool, null), rangeCompatibility(">=1.0.0 <2.0.0", "1.2.0"));
    try std.testing.expectEqual(@as(?bool, null), rangeCompatibility("workspace:*", "1.2.0"));
    try std.testing.expectEqual(@as(?bool, null), rangeCompatibility("file:../sdk", "1.2.0"));
    try std.testing.expectEqual(@as(?bool, null), rangeCompatibility("1.2", "1.2.0"));
    try std.testing.expectEqual(@as(?bool, null), rangeCompatibility("", "1.2.0"));
}

test "validate version" {
    try std.testing.expectEqualStrings("1.1", try validateVersion("1.1"));
    try std.testing.expectEqualStrings("0.2.5", try validateVersion("v0.2.5"));
    try std.testing.expectError(error.AidFailure, validateVersion("abc"));
    try std.testing.expectError(error.AidFailure, validateVersion("1"));
    try std.testing.expectError(error.AidFailure, validateVersion(""));
    try std.testing.expectError(error.AidFailure, validateVersion("1..2"));
}

test "sha256 known vectors" {
    try std.testing.expectEqualStrings("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", sha256Bytes("abc"));
    try std.testing.expectEqualStrings("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", sha256Bytes(""));
}

test "pinned digest is sha256 hex" {
    try std.testing.expectEqual(@as(usize, 64), ANDROID_SDK_SHA256.len);
}
