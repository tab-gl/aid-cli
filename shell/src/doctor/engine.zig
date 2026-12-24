//! doctor/engine.zig — diagnostic execution engine and repair orchestration.
//! Port of doctor/engine.rs.

const std = @import("std");
const main_mod = @import("../main.zig");
const doctor = @import("mod.zig");
const context_mod = @import("context.zig");
const checks_mod = @import("checks.zig");
const repair_mod = @import("repair.zig");
const term = @import("../term.zig");
const util = @import("../util.zig");

const alloc = main_mod.a;
const CheckResult = doctor.CheckResult;
const DoctorContext = context_mod.DoctorContext;
const DoctorOptions = doctor.DoctorOptions;
const DoctorReport = doctor.DoctorReport;

/// Registry mapping each diagnostic category to its read-only checks
/// (doctor/checks/mod.rs run_category).
pub fn runCategory(ctx: *const DoctorContext, category: []const u8) std.ArrayList(CheckResult) {
    var results = std.ArrayList(CheckResult).init(alloc());
    if (std.mem.eql(u8, category, "environment")) {
        results.appendSlice(checks_mod.system.checkEnvironment(ctx).items) catch {};
    } else if (std.mem.eql(u8, category, "installation")) {
        results.appendSlice(checks_mod.system.checkInstallation(ctx).items) catch {};
    } else if (std.mem.eql(u8, category, "auth")) {
        results.appendSlice(checks_mod.auth_net.checkAuth(ctx).items) catch {};
    } else if (std.mem.eql(u8, category, "network")) {
        results.appendSlice(checks_mod.auth_net.checkNetwork(ctx).items) catch {};
    } else if (std.mem.eql(u8, category, "project")) {
        results.appendSlice(checks_mod.project_sdk.checkProject(ctx).items) catch {};
    } else if (std.mem.eql(u8, category, "sdk")) {
        results.appendSlice(checks_mod.project_sdk.checkSdk(ctx).items) catch {};
    } else if (std.mem.eql(u8, category, "filesystem")) {
        results.appendSlice(checks_mod.system.checkFilesystem(ctx).items) catch {};
    } else if (std.mem.eql(u8, category, "configuration")) {
        results.appendSlice(checks_mod.system.checkConfiguration(ctx).items) catch {};
    } else if (std.mem.eql(u8, category, "updates")) {
        results.appendSlice(checks_mod.auth_net.checkUpdates(ctx).items) catch {};
    }
    return results;
}

/// Collect all distinct planned repairs for failing/warning repairable checks.
pub fn collectPlannedRepairs(ctx: *const DoctorContext, results: []const CheckResult) []doctor.PlannedRepair {
    var planned = std.ArrayList(doctor.PlannedRepair).init(alloc());
    for (results) |check| {
        if (!check.repairable) continue;
        if (check.status == .pass or check.status == .skipped) continue;
        const repair_id = check.repair_id orelse continue;
        var seen = false;
        for (planned.items) |item| {
            if (std.mem.eql(u8, item.repair_id, repair_id)) seen = true;
        }
        if (seen) continue;
        planned.append(repair_mod.plan(ctx, repair_id, check.id)) catch {};
    }
    return planned.items;
}

/// Execute all selected diagnostic categories, optionally previewing or
/// applying safe repairs.
pub fn run(ctx: *const DoctorContext, options: *const DoctorOptions) DoctorReport {
    var results = std.ArrayList(CheckResult).init(alloc());
    for (options.categories) |category| {
        const items = runCategory(ctx, category);
        results.appendSlice(items.items) catch {};
    }

    const planned_repairs: []doctor.PlannedRepair = if (options.fix or options.dry_run)
        collectPlannedRepairs(ctx, results.items)
    else
        &.{};

    var repairs = std.ArrayList(doctor.RepairResult).init(alloc());
    const should_apply = if (!options.fix or options.dry_run or planned_repairs.len == 0)
        false
    else if (options.assume_yes or options.json or !@import("../cli/commands/discover.zig").isInteractive())
        true
    else blk: {
        term.println("");
        term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.bold("PLANNED REPAIRS")}) catch "PLANNED REPAIRS");
        for (planned_repairs) |item| {
            term.println(std.fmt.allocPrint(alloc(), "    {s} {s}  {s}", .{
                term.dim(item.action),
                term.bold(item.repair_id),
                item.summary,
            }) catch item.summary);
        }
        term.println("");
        const prompt = std.fmt.allocPrint(alloc(), "  Apply {d} planned repair(s)? [y/N]", .{planned_repairs.len}) catch "Apply planned repair(s)? [y/N]";
        break :blk term.confirm(prompt);
    };

    var repaired_categories = std.ArrayList([]const u8).init(alloc());
    if (should_apply) {
        for (planned_repairs) |item| {
            const outcome = repair_mod.apply(ctx, item.repair_id, item.check_id);
            if (outcome.applied) {
                for (results.items) |*check| {
                    if (std.mem.eql(u8, check.id, item.check_id)) {
                        var seen = false;
                        for (repaired_categories.items) |c| {
                            if (std.mem.eql(u8, c, check.category)) seen = true;
                        }
                        if (!seen) repaired_categories.append(check.category) catch {};
                    }
                }
            }
            repairs.append(outcome) catch {};
        }

        // Re-evaluate only categories where a local repair succeeded, avoiding
        // any duplicate network calls for `network` or `updates`.
        if (repaired_categories.items.len > 0) {
            const offline_ctx = DoctorContext{
                .cwd = ctx.cwd,
                .config_dir = ctx.config_dir,
                .config_dir_err = ctx.config_dir_err,
                .config = ctx.config,
                .config_err = ctx.config_err,
                .offline = true,
                .env_keys = ctx.env_keys,
                .env_values = ctx.env_values,
            };
            for (repaired_categories.items) |category| {
                const refreshed = runCategory(&offline_ctx, category);
                if (std.mem.eql(u8, category, "updates")) {
                    // Preserve the original updates.availability check so no
                    // duplicate network call happens after repairs.
                    for (results.items) |check| {
                        if (std.mem.eql(u8, check.id, "updates.availability")) {
                            for (refreshed.items) |*slot| {
                                if (std.mem.eql(u8, slot.id, "updates.availability")) {
                                    slot.* = check;
                                }
                            }
                        }
                    }
                }
                replaceCategory(&results, category, refreshed.items);
            }
        }
    }

    const summary = doctor.Summary.fromChecks(results.items);
    const profile = ctx.activeProfile() orelse "default";
    return DoctorReport{
        .schema_version = doctor.SCHEMA_VERSION,
        .cli_version = doctor.VERSION,
        .generated_at = util.nowIso8601(),
        .offline = options.offline,
        .dry_run = options.dry_run,
        .profile = profile,
        .categories = options.categories,
        .summary = summary,
        .checks = results.items,
        .planned_repairs = planned_repairs,
        .repairs = repairs.items,
    };
}

fn replaceCategory(results: *std.ArrayList(CheckResult), category: []const u8, replacement: []CheckResult) void {
    var first_idx: usize = results.items.len;
    for (results.items, 0..) |check, i| {
        if (std.mem.eql(u8, check.category, category)) {
            first_idx = i;
            break;
        }
    }
    var i: usize = 0;
    while (i < results.items.len) {
        if (std.mem.eql(u8, results.items[i].category, category)) {
            _ = results.orderedRemove(i);
        } else {
            i += 1;
        }
    }
    for (replacement, 0..) |item, offset| {
        results.insert(first_idx + offset, item) catch return;
    }
}
