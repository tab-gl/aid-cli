//! doctor/checks_project_sdk.zig — project detection, `.aid.json`, recovery
//! journal, and SDK checks. Port of doctor/checks/project_sdk.rs.

const std = @import("std");
const main_mod = @import("../main.zig");
const doctor = @import("mod.zig");
const context_mod = @import("context.zig");
const util = @import("../util.zig");
const errmod = @import("../err.zig");
const storage = @import("../config/storage.zig");
const project_config = @import("../config/project_config.zig");
const paths = @import("../config/paths.zig");
const detect = @import("../project/detect.zig");
const sdk_mod = @import("../sdk/mod.zig");

const alloc = main_mod.a;
const CheckResult = doctor.CheckResult;
const DoctorContext = context_mod.DoctorContext;

const CheckList = std.ArrayList(CheckResult);

pub fn checkProject(ctx: *const DoctorContext) CheckList {
    var results = CheckList.init(alloc());

    const detected = detect.detectProjectIn(ctx.cwd) catch {
        const message = if (errmod.last_error) |le| le.message else "project detection failed";
        var check = CheckResult.fail(
            "project.detection",
            "project",
            "Project detection",
            message,
        );
        check.remediation = "Fix package.json syntax or structure in the current directory.";
        results.append(check) catch {};
        results.append(checkProjectConfig(ctx, null)) catch {};
        results.append(checkRecoveryJournal(std.fmt.allocPrint(alloc(), "{s}/{s}", .{ ctx.cwd, project_config.RECOVERY_FILE }) catch project_config.RECOVERY_FILE)) catch {};
        return results;
    };

    var check = CheckResult.pass(
        "project.detection",
        "project",
        "Project detection",
        std.fmt.allocPrint(alloc(), "{s} ({s}).", .{ detected.label, detected.kind }) catch "Project detected.",
    );
    check.putEvidence("kind", .{ .string = detected.kind });
    check.putEvidence("label", .{ .string = detected.label });
    check.putEvidence("sdk", .{ .string = detected.sdk });
    if (detected.package_manager) |pm| {
        check.putEvidence("package_manager", .{ .string = pm });
    }
    results.append(check) catch {};

    results.append(checkProjectConfig(ctx, detected)) catch {};
    results.append(checkRecoveryJournal(std.fmt.allocPrint(alloc(), "{s}/{s}", .{ ctx.cwd, project_config.RECOVERY_FILE }) catch project_config.RECOVERY_FILE)) catch {};
    return results;
}

fn checkProjectConfig(ctx: *const DoctorContext, project: ?detect.Project) CheckResult {
    const path = std.fmt.allocPrint(alloc(), "{s}/{s}", .{ ctx.cwd, project_config.CONFIG_FILE }) catch project_config.CONFIG_FILE;
    const raw = storage.readToStringChecked(path) catch {
        if (errmod.last_error) |le| {
            if (le.kind == .invalid_file_type) {
                var check = CheckResult.fail(
                    "project.config",
                    "project",
                    "Project configuration",
                    std.fmt.allocPrint(alloc(), "{s} is a symlink or non-regular file.", .{project_config.CONFIG_FILE}) catch ".aid.json is a symlink or non-regular file.",
                );
                check.remediation = "Replace .aid.json with a regular file.";
                return check;
            }
            const check = CheckResult.fail(
                "project.config",
                "project",
                "Project configuration",
                std.fmt.allocPrint(alloc(), "Could not read {s}: {s}", .{ project_config.CONFIG_FILE, le.message }) catch "Could not read .aid.json.",
            );
            return check;
        }
        return CheckResult.fail("project.config", "project", "Project configuration", "Could not read .aid.json.");
    };
    if (raw == null) {
        var check = CheckResult.pass(
            "project.config",
            "project",
            "Project configuration",
            "Current directory is not linked (no .aid.json).",
        );
        check.putEvidence("linked", .{ .bool = false });
        return check;
    }

    const value = std.json.parseFromSliceLeaky(std.json.Value, alloc(), raw.?, .{}) catch {
        var check = CheckResult.fail(
            "project.config",
            "project",
            "Project configuration",
            std.fmt.allocPrint(alloc(), "{s} contains invalid JSON.", .{project_config.CONFIG_FILE}) catch ".aid.json contains invalid JSON.",
        );
        check.remediation = "Repair .aid.json manually or relink with `aid link <app_id> --force`.";
        return check;
    };
    switch (value) {
        .object => {},
        else => {
            var check = CheckResult.fail(
                "project.config",
                "project",
                "Project configuration",
                std.fmt.allocPrint(alloc(), "{s} must contain a JSON object.", .{project_config.CONFIG_FILE}) catch ".aid.json must contain a JSON object.",
            );
            check.remediation = "Repair .aid.json manually or relink with `aid link <app_id> --force`.";
            return check;
        },
    }
    const doc = value.object;

    var errors = std.ArrayList([]const u8).init(alloc());
    var warnings = std.ArrayList([]const u8).init(alloc());

    var app_id: ?[]const u8 = null;
    if (doc.get("app_id")) |v| {
        if (v == .string) {
            const s = std.mem.trim(u8, v.string, " \t\r\n");
            if (s.len > 0) app_id = v.string;
        }
    }
    if (app_id == null) {
        errors.append("Missing or invalid app_id.") catch {};
    }
    if (doc.get("client_id")) |client_id| {
        const invalid = client_id != .null and blk: {
            if (client_id == .string) {
                const s = std.mem.trim(u8, client_id.string, " \t\r\n");
                break :blk s.len == 0;
            }
            break :blk true;
        };
        if (invalid) {
            errors.append("Invalid client_id field.") catch {};
        }
    }
    if (ctx.config) |config| {
        if (doc.get("issuer")) |v| {
            if (v == .string) {
                if (!std.mem.eql(u8, v.string, config.issuer)) {
                    errors.append(std.fmt.allocPrint(alloc(), "Issuer mismatch: .aid.json uses {s}, active issuer is {s}.", .{ v.string, config.issuer }) catch "Issuer mismatch.") catch {};
                }
            }
        }
    }
    if (project) |proj| {
        if (doc.get("project_type")) |v| {
            if (v == .string) {
                if (!std.mem.eql(u8, v.string, proj.kind)) {
                    warnings.append(std.fmt.allocPrint(alloc(), "Recorded project_type `{s}` differs from detected `{s}`.", .{ v.string, proj.kind }) catch "project_type drift detected.") catch {};
                }
            }
        }
        if (doc.get("sdk")) |v| {
            if (v == .string) {
                if (!std.mem.eql(u8, v.string, proj.sdk)) {
                    warnings.append(std.fmt.allocPrint(alloc(), "Recorded sdk `{s}` differs from detected `{s}`.", .{ v.string, proj.sdk }) catch "sdk drift detected.") catch {};
                }
            }
        }
    }

    var check = if (errors.items.len > 0)
        CheckResult.fail(
            "project.config",
            "project",
            "Project configuration",
            std.mem.join(alloc(), " ", errors.items) catch "Project configuration errors.",
        )
    else if (warnings.items.len > 0)
        CheckResult.warning(
            "project.config",
            "project",
            "Project configuration",
            std.mem.join(alloc(), " ", warnings.items) catch "Project configuration warnings.",
        )
    else
        CheckResult.pass(
            "project.config",
            "project",
            "Project configuration",
            std.fmt.allocPrint(alloc(), "Linked to app {s}.", .{app_id orelse "(unknown)"}) catch "Project linked.",
        );
    if (errors.items.len > 0) {
        check.remediation = "Check AIDC_ISSUER or run `aid link <app_id> --force`.";
    } else if (warnings.items.len > 0) {
        check.remediation = "Run `aid link <app_id> --force` or `aid setup` to inspect drift.";
    }
    check.putEvidence("linked", .{ .bool = true });
    if (app_id) |id| {
        check.putEvidence("app_id", .{ .string = id });
    }
    if (doc.get("client_id")) |cid| {
        if (cid == .string) check.putEvidence("client_id", .{ .string = cid.string });
    }
    return check;
}

fn checkRecoveryJournal(path: []const u8) CheckResult {
    const raw = storage.readToStringChecked(path) catch {
        if (errmod.last_error) |le| {
            if (le.kind == .invalid_file_type) {
                return CheckResult.fail(
                    "project.recovery",
                    "project",
                    "Setup recovery journal",
                    std.fmt.allocPrint(alloc(), "{s} is a symlink or non-regular file.", .{project_config.RECOVERY_FILE}) catch "Recovery journal is a symlink or non-regular file.",
                );
            }
            return CheckResult.warning(
                "project.recovery",
                "project",
                "Setup recovery journal",
                std.fmt.allocPrint(alloc(), "Could not read {s}: {s}", .{ project_config.RECOVERY_FILE, le.message }) catch "Could not read recovery journal.",
            );
        }
        return CheckResult.warning("project.recovery", "project", "Setup recovery journal", "Could not read recovery journal.");
    };
    if (raw == null) {
        return CheckResult.pass(
            "project.recovery",
            "project",
            "Setup recovery journal",
            "No interrupted setup record.",
        );
    }
    const value = std.json.parseFromSliceLeaky(std.json.Value, alloc(), raw.?, .{}) catch {
        var check = CheckResult.fail(
            "project.recovery",
            "project",
            "Setup recovery journal",
            std.fmt.allocPrint(alloc(), "{s} exists and contains invalid JSON.", .{project_config.RECOVERY_FILE}) catch "Recovery journal contains invalid JSON.",
        );
        check.remediation = "Inspect .aid-setup-recovery.json manually before removing it.";
        return check;
    };
    var stage: []const u8 = "unknown";
    if (value == .object) {
        if (value.object.get("stage")) |s| {
            if (s == .string) stage = s.string;
        }
    }
    var check = CheckResult.warning(
        "project.recovery",
        "project",
        "Setup recovery journal",
        std.fmt.allocPrint(alloc(), "{s} is present (stage: {s}).", .{ project_config.RECOVERY_FILE, stage }) catch "Interrupted setup record present.",
    );
    check.putEvidence("stage", .{ .string = stage });
    check.remediation = "Run `aid setup --recover` to inspect or clean up interrupted setup resources.";
    return check;
}

pub fn checkSdk(ctx: *const DoctorContext) CheckList {
    var results = CheckList.init(alloc());
    const project = detect.detectProjectIn(ctx.cwd) catch {
        results.append(CheckResult.skipped(
            "sdk.status",
            "sdk",
            "SDK status",
            "Skipped because project detection failed.",
        )) catch {};
        return results;
    };

    const doc: ?std.json.Value = blk: {
        const path = std.fmt.allocPrint(alloc(), "{s}/{s}", .{ ctx.cwd, project_config.CONFIG_FILE }) catch break :blk null;
        const raw = (storage.readToStringChecked(path) catch break :blk null) orelse break :blk null;
        const value = std.json.parseFromSliceLeaky(std.json.Value, alloc(), raw, .{}) catch break :blk null;
        break :blk value;
    };

    switch (project.sdk_mode) {
        .manual => {
            var check = CheckResult.pass(
                "sdk.status",
                "sdk",
                "SDK status",
                "Manual integration (no build-time SDK required).",
            );
            check.putEvidence("sdk", .{ .string = project.sdk });
            check.putEvidence("mode", .{ .string = "manual" });
            results.append(check) catch {};
        },
        .build => {
            results.append(checkJsSdk(ctx.cwd, project, doc)) catch {};
        },
        .android => {
            results.append(checkAndroidSdk(ctx.cwd, project, doc)) catch {};
        },
    }
    return results;
}

fn checkJsSdk(root: []const u8, project: detect.Project, doc: ?std.json.Value) CheckResult {
    const manager = project.package_manager orelse "npm";
    const manager_ok = util.commandExists(manager);
    const declared = detect.declaredDependencyVersion(root, project.sdk);
    const installed = detect.installedSdkVersion(root, project.sdk);
    var recorded: ?[]const u8 = null;
    if (doc) |d| {
        if (d == .object) {
            if (d.object.get("sdk_version")) |v| {
                if (v == .string) recorded = v.string;
            }
        }
    }

    const legacy_pkg = detect.declaredDependencyVersion(root, detect.LEGACY_SDK_PACKAGE);
    const legacy_cfg = blk: {
        if (doc) |d| {
            if (d == .object) {
                if (d.object.get("sdk")) |v| {
                    if (v == .string) break :blk std.mem.eql(u8, v.string, detect.LEGACY_SDK_PACKAGE);
                }
            }
        }
        break :blk false;
    };
    const pinned: ?[]const u8 = blk: {
        if (doc) |d| {
            if (d == .object) {
                if (d.object.get("sdk_pin")) |v| {
                    if (v == .string) {
                        const s = std.mem.trim(u8, v.string, " \t\r\n");
                        if (s.len > 0) break :blk v.string;
                    }
                }
            }
        }
        break :blk null;
    };

    var warnings = std.ArrayList([]const u8).init(alloc());
    var errors = std.ArrayList([]const u8).init(alloc());
    if (legacy_pkg != null or legacy_cfg) {
        warnings.append("Legacy `ace-id-sdk` detected; it was renamed to `ace-id`. Run `aid migrate`.") catch {};
    }
    if (pinned != null and installed != null) {
        if (!std.mem.eql(u8, pinned.?, installed.?)) {
            errors.append(std.fmt.allocPrint(alloc(), "SDK is pinned to {s} in .aid.json, but installed version is {s}.", .{ pinned.?, installed.? }) catch "SDK pin mismatch.") catch {};
        }
    }
    if (!manager_ok) {
        warnings.append(std.fmt.allocPrint(alloc(), "Package manager `{s}` was not found on PATH.", .{manager}) catch "Package manager not found on PATH.") catch {};
    }
    if (declared == null) {
        warnings.append(std.fmt.allocPrint(alloc(), "{s} is not declared in package.json.", .{project.sdk}) catch "SDK not declared in package.json.") catch {};
    }
    if (declared != null and installed == null) {
        warnings.append(std.fmt.allocPrint(alloc(), "{s} is declared in package.json but not installed in node_modules.", .{project.sdk}) catch "SDK declared but not installed.") catch {};
    }
    if (declared != null and installed != null) {
        if (sdk_mod.rangeCompatibility(declared.?, installed.?) == false) {
            errors.append(std.fmt.allocPrint(alloc(), "Installed {s} {s} does not satisfy declared range {s}.", .{ project.sdk, installed.?, declared.? }) catch "Installed SDK does not satisfy the declared range.") catch {};
        }
    }
    if (recorded != null and installed != null) {
        if (!std.mem.eql(u8, recorded.?, installed.?)) {
            warnings.append(std.fmt.allocPrint(alloc(), "Recorded sdk_version {s} differs from installed {s}.", .{ recorded.?, installed.? }) catch "Recorded sdk_version differs from installed.") catch {};
        }
    }

    var check = if (errors.items.len > 0)
        CheckResult.fail("sdk.status", "sdk", "SDK status", std.mem.join(alloc(), " ", errors.items) catch "SDK errors.")
    else if (warnings.items.len > 0)
        CheckResult.warning("sdk.status", "sdk", "SDK status", std.mem.join(alloc(), " ", warnings.items) catch "SDK warnings.")
    else
        CheckResult.pass(
            "sdk.status",
            "sdk",
            "SDK status",
            std.fmt.allocPrint(alloc(), "{s} {s} matches declared range {s}.", .{ project.sdk, installed orelse "?", declared orelse "?" }) catch "SDK status OK.",
        );
    if (errors.items.len > 0) {
        check.remediation = "Run `aid sdk repair` or reinstall dependencies.";
    } else if (warnings.items.len > 0) {
        check.remediation = "Run `aid sdk install` or `aid sdk repair`.";
    }
    check.putEvidence("sdk", .{ .string = project.sdk });
    check.putEvidence("mode", .{ .string = "build" });
    check.putEvidence("package_manager", .{ .string = manager });
    check.putEvidence("package_manager_available", .{ .bool = manager_ok });
    if (declared) |d| {
        check.putEvidence("declared_version", .{ .string = d });
    }
    if (installed) |i| {
        check.putEvidence("installed_version", .{ .string = i });
    }
    return check;
}

fn checkAndroidSdk(root: []const u8, project: detect.Project, doc: ?std.json.Value) CheckResult {
    const default_rel = std.fmt.allocPrint(alloc(), "{s}/{s}", .{ sdk_mod.ANDROID_SDK_DIR, sdk_mod.ANDROID_SDK_ASSET }) catch sdk_mod.ANDROID_SDK_ASSET;
    var rel: []const u8 = default_rel;
    if (doc) |d| {
        if (d == .object) {
            if (d.object.get("sdk_path")) |v| {
                if (v == .string) rel = v.string;
            }
        }
    }
    const resolved = paths.ensureWithin(root, rel) catch {
        var check = CheckResult.fail(
            "sdk.status",
            "sdk",
            "SDK status",
            std.fmt.allocPrint(alloc(), "Configured sdk_path `{s}` escapes the project directory.", .{rel}) catch "Configured sdk_path escapes the project directory.",
        );
        check.putEvidence("sdk", .{ .string = project.sdk });
        check.putEvidence("mode", .{ .string = "android" });
        check.remediation = "Set sdk_path inside the project directory and run `aid sdk repair`.";
        return check;
    };

    const info = blk: {
        const meta = std.fs.cwd().statFile(resolved) catch break :blk null;
        if (meta.kind != .file) break :blk null;
        break :blk meta;
    };
    if (info == null) {
        var check = CheckResult.warning(
            "sdk.status",
            "sdk",
            "SDK status",
            std.fmt.allocPrint(alloc(), "Android SDK artifact missing at {s}.", .{rel}) catch "Android SDK artifact missing.",
        );
        check.putEvidence("sdk", .{ .string = project.sdk });
        check.putEvidence("mode", .{ .string = "android" });
        check.putEvidence("artifact_path", .{ .string = rel });
        check.remediation = "Run `aid sdk install` to download and verify the pinned 1.1 artifact.";
        return check;
    }

    const verified_result: error{AidFailure}!bool = sdk_mod.verifyAndroidArtifact(resolved);
    if (verified_result) |verified| {
        if (verified) {
            var check = CheckResult.pass(
                "sdk.status",
                "sdk",
                "SDK status",
                std.fmt.allocPrint(alloc(), "Android SDK 1.1 verified at {s}.", .{rel}) catch "Android SDK verified.",
            );
            check.putEvidence("sdk", .{ .string = project.sdk });
            check.putEvidence("mode", .{ .string = "android" });
            check.putEvidence("artifact_path", .{ .string = rel });
            check.putEvidence("artifact_verified", .{ .bool = true });
            return check;
        }
        var check = CheckResult.fail(
            "sdk.status",
            "sdk",
            "SDK status",
            std.fmt.allocPrint(alloc(), "Android SDK artifact at {s} does not match the pinned 1.1 SHA-256.", .{rel}) catch "Android SDK artifact does not match the pinned SHA-256.",
        );
        check.putEvidence("sdk", .{ .string = project.sdk });
        check.putEvidence("mode", .{ .string = "android" });
        check.putEvidence("artifact_path", .{ .string = rel });
        check.putEvidence("artifact_verified", .{ .bool = false });
        check.remediation = "Run `aid sdk repair` to reinstall the verified artifact.";
        return check;
    } else |_| {
        const message = if (errmod.last_error) |le| le.message else "could not read artifact";
        var check = CheckResult.fail(
            "sdk.status",
            "sdk",
            "SDK status",
            std.fmt.allocPrint(alloc(), "Could not read Android SDK artifact at {s}: {s}", .{ rel, message }) catch "Could not read Android SDK artifact.",
        );
        check.putEvidence("artifact_path", .{ .string = rel });
        return check;
    }
}
