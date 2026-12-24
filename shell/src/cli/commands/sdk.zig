//! cli/commands/sdk.zig — inspect, pin, unpin, repair project SDK dependencies.
//! Port of rust/crates/aid-cli/src/cli/commands/sdk.rs.
//!
//! Offline paths (status/pin/unpin, package-manager build mode) are faithful
//! Zig ports. Android-mode install/upgrade/repair download the artifact from
//! the release host — that flow needs an `aid_sdk_install` entry in the C ABI
//! (the agreed 8-function set does not include one), so those paths return an
//! explicit error until the ABI is extended; the Rust binary stays the
//! fallback for them.

const std = @import("std");
const main_mod = @import("../../main.zig");
const term = @import("../../term.zig");
const errmod = @import("../../err.zig");
const paths = @import("../../config/paths.zig");
const project_config = @import("../../config/project_config.zig");
const config_mod = @import("../../config/config.zig");
const detect = @import("../../project/detect.zig");
const sdk = @import("../../sdk/mod.zig");
const projects_mod = @import("../../config/projects.zig");

const alloc = main_mod.a;

const USAGE = "Usage: aid sdk <status|install|pin|unpin|upgrade|repair> [options]";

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
    if (std.mem.eql(u8, first, "status")) return runStatus(rest);
    if (std.mem.eql(u8, first, "install")) return runInstall(rest);
    if (std.mem.eql(u8, first, "pin")) return runPin(rest);
    if (std.mem.eql(u8, first, "unpin")) return runUnpin(rest);
    if (std.mem.eql(u8, first, "upgrade") or std.mem.eql(u8, first, "update")) return runUpgrade(rest);
    if (std.mem.eql(u8, first, "repair")) return runRepair(rest);
    return errmod.failMsg(std.fmt.allocPrint(alloc(), "Unknown sdk subcommand: {s}\n{s}", .{ first, USAGE }) catch USAGE);
}

fn printHelp() void {
    term.println(USAGE);
    term.println("");
    term.println("SUBCOMMANDS");
    term.println("  status [--json]                  Inspect detected SDK, version compatibility, pin, and checksums");
    term.println("  install [<version>] [--force]    Install the project SDK (optionally at an exact version)");
    term.println("  pin <version> [--json]           Pin the project SDK version in .aid.json");
    term.println("  unpin [--json]                   Remove the pinned SDK version from .aid.json");
    term.println("  upgrade [--force]                Upgrade the project SDK (respects sdk_pin unless --force)");
    term.println("  repair                           Restore a missing, mismatched, or corrupted SDK installation");
}

fn currentRoot() error{AidFailure}![]const u8 {
    const cwd = projects_mod.currentDir() orelse {
        return errmod.failMsg("Could not inspect project directory.");
    };
    return cwd;
}

fn runStatus(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    var as_json = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println("Usage: aid sdk status [--json]");
            return;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else {
            return errmod.failMsg(std.fmt.allocPrint(alloc(), "Unknown flag for `aid sdk status`: {s}\nUsage: aid sdk status [--json]", .{arg}) catch "Unknown flag.");
        }
    }

    const root = try currentRoot();
    const status = try sdk.inspectStatus(root);
    if (as_json) {
        return term.jsonOutput(sdk.statusToJson(status));
    }
    printStatus(status);
}

fn printStatus(status: sdk.SdkStatus) void {
    term.println(term.bold("Ace ID SDK Status"));
    term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Project:"), 18), status.project_type }) catch "");
    term.println(std.fmt.allocPrint(alloc(), "  {s} {s} ({s})", .{ padChars(term.dim("SDK:"), 18), status.sdk, status.sdk_mode }) catch "");
    if (status.package_manager) |manager| {
        term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Package manager:"), 18), manager }) catch "");
    }
    if (status.declared_version) |declared| {
        term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Declared:"), 18), declared }) catch "");
    }
    if (status.installed_version) |installed| {
        term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Installed:"), 18), installed }) catch "");
    }
    if (status.pinned_version) |pinned| {
        term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Pinned:"), 18), pinned }) catch "");
    }
    if (status.legacy_sdk_detected) {
        term.println(std.fmt.allocPrint(alloc(), "  {s} {s} (renamed to {s})", .{ padChars(term.dim("Legacy SDK:"), 18), detect.LEGACY_SDK_PACKAGE, detect.SDK_PACKAGE }) catch "");
    }
    if (status.compatible) |compatible| {
        const label: []const u8 = if (compatible) "yes" else "no";
        term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Compatible:"), 18), label }) catch "");
    }
    if (status.artifact_path) |artifact_path| {
        term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Artifact:"), 18), artifact_path }) catch "");
    }
    if (status.artifact_verified) |verified| {
        const label: []const u8 = if (verified) "verified" else "failed";
        term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ padChars(term.dim("Checksum:"), 18), label }) catch "");
    }
    if (status.issues.len == 0) {
        term.success("No SDK issues detected.");
    } else {
        term.println("");
        for (status.issues) |issue| {
            term.warn(issue);
        }
    }
}

/// Pad to `width` codepoints (Rust's `{:<18}` semantics on a plain label).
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

fn parseForce(argv: []const []const u8, usage: []const u8) error{AidFailure}!?bool {
    var force = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println(usage);
            return null;
        } else if (std.mem.eql(u8, arg, "--force") or std.mem.eql(u8, arg, "-f")) {
            force = true;
        } else {
            errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Unknown flag: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        }
    }
    return force;
}

fn runInstall(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid sdk install [<version>] [--force]";
    var force = false;
    var requested_version: ?[]const u8 = null;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println(usage);
            return;
        } else if (std.mem.eql(u8, arg, "--force") or std.mem.eql(u8, arg, "-f")) {
            force = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Unknown flag: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        } else if (requested_version == null) {
            requested_version = try sdk.validateVersion(arg);
        } else {
            errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Unexpected argument: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        }
    }
    const root = try currentRoot();
    const project = try detect.detectProjectIn(root);
    const status_before = try sdk.inspectStatus(root);
    const desired_version = requested_version orelse status_before.pinned_version;

    switch (project.sdk_mode) {
        .manual => {
            term.info(std.fmt.allocPrint(alloc(), "{s} projects use manual SDK setup; no package was installed.", .{project.label}) catch "");
            return;
        },
        .build => {
            const manager = project.package_manager orelse "npm";
            const declared = sdk.hasDependency(root, project.sdk);
            const installed = detect.installedSdkVersion(root, project.sdk);
            const matches_desired = blk: {
                if (desired_version != null and installed != null) {
                    break :blk std.mem.eql(u8, desired_version.?, installed.?);
                }
                if (desired_version == null and installed != null) break :blk true;
                break :blk false;
            };
            if (declared and matches_desired and !force) {
                term.success(std.fmt.allocPrint(alloc(), "{s} is already installed ({s}).", .{ project.sdk, installed orelse "unknown" }) catch "Already installed.");
                return;
            }
            const command = if (desired_version) |ver|
                sdk.packageInstallVersionCommand(manager, project.sdk, ver)
            else
                sdk.packageInstallCommand(manager, project.sdk);
            term.info(std.fmt.allocPrint(alloc(), "Running `{s} {s}`...", .{ command.exe, joinArgs(command.args) }) catch "");
            try sdk.runPackageCommand(root, command);
            const version = detect.installedSdkVersion(root, project.sdk) orelse desired_version;
            try syncProjectSdkMetadata(root, null, version);
            term.success(std.fmt.allocPrint(alloc(), "Installed {s}{s}.", .{
                project.sdk,
                if (version) |v| (std.fmt.allocPrint(alloc(), "@{s}", .{v}) catch "") else "",
            }) catch "Installed.");
        },
        .android => {
            if (desired_version) |ver| {
                if (!std.mem.eql(u8, ver, sdk.ANDROID_SDK_RELEASE)) {
                    errmod.last_error = errmod.withKind(.sdk_error, std.fmt.allocPrint(alloc(), "Android SDK version `{s}` is not supported; only `{s}` has a verified SHA-256 checksum.", .{ ver, sdk.ANDROID_SDK_RELEASE }) catch "Unsupported Android SDK version.");
                    return error.AidFailure;
                }
            }
            _ = try config_mod.fromEnv();
            const status = try sdk.inspectStatus(root);
            if (status.artifact_verified == true and !force) {
                const default_path = std.fmt.allocPrint(alloc(), "{s}/{s}", .{ sdk.ANDROID_SDK_DIR, sdk.ANDROID_SDK_ASSET }) catch "";
                term.success(std.fmt.allocPrint(alloc(), "Android SDK {s} is already installed and verified at {s}.", .{ sdk.ANDROID_SDK_RELEASE, status.artifact_path orelse default_path }) catch "Already installed.");
                return;
            }
            return androidInstallNotInAbi();
        },
    }
}

fn androidInstallNotInAbi() error{AidFailure, OutOfMemory}!void {
    errmod.last_error = errmod.newError("Downloading the Android SDK requires the release host; this build does not bundle the download helper yet. Run `aid sdk install` with the Rust binary (aid-cli v2.1.x) for Android installs.");
    return error.AidFailure;
}

fn joinArgs(args: []const []const u8) []const u8 {
    return std.mem.join(alloc(), " ", args) catch "";
}

fn runPin(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid sdk pin <version> [--json]";
    var raw_version: ?[]const u8 = null;
    var as_json = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println(usage);
            return;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Unknown flag: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        } else if (raw_version == null) {
            raw_version = arg;
        } else {
            errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Unexpected argument: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        }
    }
    const raw = raw_version orelse {
        return errmod.failMsg(usage);
    };
    const version = try sdk.validateVersion(raw);
    const root = try currentRoot();
    const project = try detect.detectProjectIn(root);
    if (project.sdk_mode == .android and !std.mem.eql(u8, version, sdk.ANDROID_SDK_RELEASE)) {
        errmod.last_error = errmod.withKind(.sdk_error, std.fmt.allocPrint(alloc(), "Android SDK can only be pinned to verified release `{s}`.", .{sdk.ANDROID_SDK_RELEASE}) catch "Unsupported pin.");
        return error.AidFailure;
    }

    const file = paths.join(root, project_config.CONFIG_FILE);
    var doc = (try project_config.read(file, project_config.CONFIG_FILE)) orelse project_config.Doc.init(alloc());
    if (doc.get("sdk") == null and project.sdk.len != 0) {
        try doc.put("sdk", .{ .string = project.sdk });
    }
    try doc.put("sdk_pin", .{ .string = version });
    try project_config.write(file, doc);

    if (as_json) {
        var root_obj = std.json.ObjectMap.init(alloc());
        try root_obj.put("schema_version", .{ .integer = 1 });
        try root_obj.put("sdk", .{ .string = project.sdk });
        try root_obj.put("pinned_version", .{ .string = version });
        try root_obj.put("config_file", .{ .string = project_config.CONFIG_FILE });
        return term.jsonOutput(std.json.Value{ .object = root_obj });
    }
    term.success(std.fmt.allocPrint(alloc(), "Pinned {s} to {s} in {s}.", .{
        if (project.sdk.len == 0) "SDK" else project.sdk,
        version,
        project_config.CONFIG_FILE,
    }) catch "Pinned.");
}

fn runUnpin(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid sdk unpin [--json]";
    var as_json = false;
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println(usage);
            return;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else {
            return errmod.failMsg(std.fmt.allocPrint(alloc(), "Unknown flag: {s}\n{s}", .{ arg, usage }) catch usage);
        }
    }
    const root = try currentRoot();
    const file = paths.join(root, project_config.CONFIG_FILE);
    var previous: ?[]const u8 = null;
    if (try project_config.read(file, project_config.CONFIG_FILE)) |doc_in| {
        var doc = doc_in;
        if (doc.get("sdk_pin")) |removed| {
            if (removed == .string) previous = removed.string;
        }
        if (previous != null) {
            _ = doc.orderedRemove("sdk_pin");
            try project_config.write(file, doc);
        }
    }
    if (as_json) {
        var root_obj = std.json.ObjectMap.init(alloc());
        try root_obj.put("schema_version", .{ .integer = 1 });
        try root_obj.put("pinned_version", .null);
        try root_obj.put("previous_pin", if (previous) |p| std.json.Value{ .string = p } else .null);
        return term.jsonOutput(std.json.Value{ .object = root_obj });
    }
    if (previous) |prev| {
        term.success(std.fmt.allocPrint(alloc(), "Removed SDK version pin ({s}) from {s}.", .{ prev, project_config.CONFIG_FILE }) catch "Removed pin.");
    } else {
        term.info("No SDK version pin is currently configured.");
    }
}

fn runUpgrade(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid sdk upgrade [--force]";
    const force = (try parseForce(argv, usage)) orelse return;
    const root = try currentRoot();
    const project = try detect.detectProjectIn(root);
    const status_before = try sdk.inspectStatus(root);
    if (status_before.pinned_version) |pin| {
        if (!force) {
            errmod.last_error = errmod.withKind(.sdk_error, std.fmt.allocPrint(alloc(), "SDK is pinned to {s} in {s}. Run `aid sdk unpin` or pass --force to upgrade.", .{ pin, project_config.CONFIG_FILE }) catch "SDK is pinned.");
            return error.AidFailure;
        }
    }

    switch (project.sdk_mode) {
        .manual => {
            term.info(std.fmt.allocPrint(alloc(), "{s} projects use manual SDK setup; update your script include directly.", .{project.label}) catch "");
            return;
        },
        .build => {
            const manager = project.package_manager orelse "npm";
            if (!sdk.hasDependency(root, project.sdk) and !force) {
                return errmod.failMsg(std.fmt.allocPrint(alloc(), "{s} is not listed in package.json. Run `aid sdk install` first, or pass --force.", .{project.sdk}) catch "SDK not listed.");
            }
            const command = sdk.packageUpgradeCommand(manager, project.sdk);
            term.info(std.fmt.allocPrint(alloc(), "Running `{s} {s}`...", .{ command.exe, joinArgs(command.args) }) catch "");
            try sdk.runPackageCommand(root, command);
            const version = detect.installedSdkVersion(root, project.sdk);
            try syncProjectSdkMetadata(root, null, version);
            term.success(std.fmt.allocPrint(alloc(), "Upgraded {s}{s}.", .{
                project.sdk,
                if (version) |v| (std.fmt.allocPrint(alloc(), " to {s}", .{v}) catch "") else "",
            }) catch "Upgraded.");
        },
        .android => {
            const status = try sdk.inspectStatus(root);
            if (status.artifact_verified == true and !force) {
                term.success(std.fmt.allocPrint(alloc(), "Android SDK is already at the pinned release ({s}).", .{sdk.ANDROID_SDK_RELEASE}) catch "Already pinned.");
                return;
            }
            return androidInstallNotInAbi();
        },
    }
}

fn runRepair(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    if (argv.len > 0) {
        const arg = argv[0];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println("Usage: aid sdk repair");
            return;
        }
        return errmod.failMsg(std.fmt.allocPrint(alloc(), "Unknown flag for `aid sdk repair`: {s}\nUsage: aid sdk repair", .{arg}) catch "Unknown flag.");
    }

    const root = try currentRoot();
    const status = try sdk.inspectStatus(root);
    if (status.issues.len == 0) {
        term.success("SDK installation is already healthy; nothing to repair.");
        return;
    }

    const project = try detect.detectProjectIn(root);
    switch (project.sdk_mode) {
        .manual => {
            term.info(std.fmt.allocPrint(alloc(), "{s} projects use manual SDK setup; nothing to repair automatically.", .{project.label}) catch "");
            return;
        },
        .build => {
            const manager = project.package_manager orelse "npm";
            const needs_restore = status.declared_version != null and
                (status.installed_version == null or status.compatible == false);
            const needs_add = status.declared_version == null;

            if (needs_restore) {
                const command = sdk.packageRestoreCommand(manager);
                term.info(std.fmt.allocPrint(alloc(), "Running `{s} {s}`...", .{ command.exe, joinArgs(command.args) }) catch "");
                try sdk.runPackageCommand(root, command);
            } else if (needs_add) {
                const command = sdk.packageInstallCommand(manager, project.sdk);
                term.info(std.fmt.allocPrint(alloc(), "Running `{s} {s}`...", .{ command.exe, joinArgs(command.args) }) catch "");
                try sdk.runPackageCommand(root, command);
            }

            const version = detect.installedSdkVersion(root, project.sdk);
            try syncProjectSdkMetadata(root, null, version);
            const after = try sdk.inspectStatus(root);
            if (after.issues.len == 0) {
                term.success("SDK installation repaired.");
                return;
            }
            for (after.issues) |issue| {
                term.warn(issue);
            }
            return errmod.failMsg("SDK repair completed, but one or more issues remain.");
        },
        .android => {
            return androidInstallNotInAbi();
        },
    }
}

fn syncProjectSdkMetadata(root: []const u8, sdk_path: ?[]const u8, sdk_version: ?[]const u8) error{AidFailure, OutOfMemory}!void {
    const file = paths.join(root, project_config.CONFIG_FILE);
    var config = (try project_config.read(file, project_config.CONFIG_FILE)) orelse return;
    var changed = false;
    if (sdk_path) |p| {
        const current = project_config.strField(config, "sdk_path");
        if (current == null or !std.mem.eql(u8, current.?, p)) {
            try config.put("sdk_path", .{ .string = p });
            changed = true;
        }
    }
    if (sdk_version) |v| {
        const current = project_config.strField(config, "sdk_version");
        if (current == null or !std.mem.eql(u8, current.?, v)) {
            try config.put("sdk_version", .{ .string = v });
            changed = true;
        }
    }
    if (changed) {
        try project_config.write(file, config);
    }
}
