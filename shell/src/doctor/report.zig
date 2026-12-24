//! doctor/report.zig — human-readable, copyable diagnostic, and JSON
//! formatting for `aid doctor`. Port of doctor/report.rs.

const std = @import("std");
const main_mod = @import("../main.zig");
const doctor = @import("mod.zig");
const context_mod = @import("context.zig");
const term = @import("../term.zig");
const util = @import("../util.zig");

const alloc = main_mod.a;
const DoctorReport = doctor.DoctorReport;
const CheckResult = doctor.CheckResult;

fn objCount(map: std.json.ObjectMap) usize {
    return map.count();
}

/// Serialise the report with serde field order (serde_json parity):
/// schema_version, cli_version, generated_at, offline, dry_run, profile,
/// categories, summary{total,passed,warnings,failed,skipped}, checks[...],
/// [planned_repairs], repairs.
pub fn reportToJson(report: *const DoctorReport) std.json.Value {
    var root = std.json.ObjectMap.init(alloc());
    root.put("schema_version", .{ .integer = @intCast(report.schema_version) }) catch {};
    root.put("cli_version", .{ .string = report.cli_version }) catch {};
    root.put("generated_at", .{ .string = report.generated_at }) catch {};
    root.put("offline", .{ .bool = report.offline }) catch {};
    root.put("dry_run", .{ .bool = report.dry_run }) catch {};
    root.put("profile", .{ .string = report.profile }) catch {};
    var categories = std.json.Array.init(alloc());
    for (report.categories) |category| {
        categories.append(.{ .string = category }) catch {};
    }
    root.put("categories", .{ .array = categories }) catch {};

    var summary = std.json.ObjectMap.init(alloc());
    summary.put("total", .{ .integer = @intCast(report.summary.total) }) catch {};
    summary.put("passed", .{ .integer = @intCast(report.summary.passed) }) catch {};
    summary.put("warnings", .{ .integer = @intCast(report.summary.warnings) }) catch {};
    summary.put("failed", .{ .integer = @intCast(report.summary.failed) }) catch {};
    summary.put("skipped", .{ .integer = @intCast(report.summary.skipped) }) catch {};
    root.put("summary", .{ .object = summary }) catch {};

    var checks = std.json.Array.init(alloc());
    for (report.checks) |*check| {
        checks.append(checkToJson(check)) catch {};
    }
    root.put("checks", .{ .array = checks }) catch {};

    if (report.planned_repairs.len > 0) {
        var planned = std.json.Array.init(alloc());
        for (report.planned_repairs) |item| {
            var obj = std.json.ObjectMap.init(alloc());
            obj.put("repair_id", .{ .string = item.repair_id }) catch {};
            obj.put("check_id", .{ .string = item.check_id }) catch {};
            obj.put("target", .{ .string = item.target }) catch {};
            obj.put("action", .{ .string = item.action }) catch {};
            obj.put("summary", .{ .string = item.summary }) catch {};
            planned.append(.{ .object = obj }) catch {};
        }
        root.put("planned_repairs", .{ .array = planned }) catch {};
    }

    var repairs = std.json.Array.init(alloc());
    for (report.repairs) |item| {
        var obj = std.json.ObjectMap.init(alloc());
        obj.put("repair_id", .{ .string = item.repair_id }) catch {};
        obj.put("check_id", .{ .string = item.check_id }) catch {};
        obj.put("applied", .{ .bool = item.applied }) catch {};
        obj.put("message", .{ .string = item.message }) catch {};
        repairs.append(.{ .object = obj }) catch {};
    }
    root.put("repairs", .{ .array = repairs }) catch {};

    return .{ .object = root };
}

/// CheckResult serde order: id, category, title, status, severity, message,
/// [evidence], [remediation], repairable, repair_id.
pub fn checkToJson(check: *const CheckResult) std.json.Value {
    var obj = std.json.ObjectMap.init(alloc());
    obj.put("id", .{ .string = check.id }) catch {};
    obj.put("category", .{ .string = check.category }) catch {};
    obj.put("title", .{ .string = check.title }) catch {};
    obj.put("status", .{ .string = doctor.statusLabel(check.status) }) catch {};
    obj.put("severity", .{ .string = doctor.severityLabel(check.severity) }) catch {};
    obj.put("message", .{ .string = check.message }) catch {};
    if (check.evidence.count() > 0) {
        obj.put("evidence", .{ .object = check.evidence }) catch {};
    }
    if (check.remediation) |remediation| {
        obj.put("remediation", .{ .string = remediation }) catch {};
    }
    obj.put("repairable", .{ .bool = check.repairable }) catch {};
    obj.put("repair_id", if (check.repair_id) |id| std.json.Value{ .string = id } else .null) catch {};
    return .{ .object = obj };
}

pub fn printJson(report: *const DoctorReport) void {
    term.jsonOutput(reportToJson(report));
}

/// Emit a secret-safe Markdown diagnostic block suitable for bug reports.
pub fn printCopyableReport(report: *const DoctorReport) void {
    const platform = std.fmt.allocPrint(alloc(), "{s}/{s}", .{ osName(), archName() }) catch "unknown";
    term.println("```markdown");
    term.println("## Ace ID CLI Diagnostic Report");
    term.println(std.fmt.allocPrint(alloc(), "- **CLI version:** {s}", .{report.cli_version}) catch "- **CLI version:**");
    term.println(std.fmt.allocPrint(alloc(), "- **Platform:** {s}", .{platform}) catch "- **Platform:**");
    term.println(std.fmt.allocPrint(alloc(), "- **Profile:** {s}", .{report.profile}) catch "- **Profile:**");
    term.println(std.fmt.allocPrint(alloc(), "- **Generated:** {s}", .{report.generated_at}) catch "- **Generated:**");
    term.println(std.fmt.allocPrint(alloc(), "- **Offline:** {}", .{report.offline}) catch "- **Offline:**");
    const s = report.summary;
    term.println(std.fmt.allocPrint(alloc(), "- **Summary:** {d} passed, {d} warnings, {d} failed, {d} skipped ({d} total)", .{
        s.passed, s.warnings, s.failed, s.skipped, s.total,
    }) catch "- **Summary:**");

    var notable = std.ArrayList(*const CheckResult).init(alloc());
    for (report.checks) |*check| {
        if (check.status == .fail or check.status == .warning) notable.append(check) catch {};
    }
    if (notable.items.len > 0) {
        term.println("");
        term.println("### Findings");
        for (notable.items) |check| {
            const level = if (check.status == .fail) "FAIL" else "WARN";
            const msg = util.sanitizeTerminalText(check.message, false);
            term.println(std.fmt.allocPrint(alloc(), "- `[{s}]` `{s}`: {s}", .{ level, check.id, msg }) catch "- finding");
            if (check.remediation) |fix| {
                term.println(std.fmt.allocPrint(alloc(), "  - Fix: {s}", .{util.sanitizeTerminalText(fix, false)}) catch "  - Fix");
            }
        }
    }
    if (report.planned_repairs.len > 0 and report.repairs.len == 0) {
        term.println("");
        term.println("### Planned repairs (not applied)");
        for (report.planned_repairs) |item| {
            term.println(std.fmt.allocPrint(alloc(), "- `{s}` ({s}): {s}", .{ item.repair_id, item.action, item.summary }) catch "- planned repair");
        }
    }
    term.println("```");
}

pub fn printHuman(report: *const DoctorReport, verbose: bool) void {
    term.heading("DOCTOR");
    if (!std.mem.eql(u8, report.profile, "default")) {
        term.println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ term.dim("Profile:"), term.bold(report.profile) }) catch "");
    }
    if (report.offline) {
        term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.dim("Offline mode: network checks are skipped.")}) catch "");
    }
    if (report.dry_run) {
        term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.dim("Dry-run mode: no repairs will be applied.")}) catch "");
    }

    for (report.categories) |category| {
        var items = std.ArrayList(*const CheckResult).init(alloc());
        for (report.checks) |*check| {
            if (std.mem.eql(u8, check.category, category)) items.append(check) catch {};
        }
        if (items.items.len == 0) continue;

        term.println("");
        term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.bold(upperLabel(category))}) catch "");
        for (items.items) |check| {
            const marker = if (term.isScreenReader())
                switch (check.status) {
                    .pass => "PASS:",
                    .warning => "WARN:",
                    .fail => "FAIL:",
                    .skipped => "SKIP:",
                }
            else
                switch (check.status) {
                    .pass => term.green(term.glyph("✓", "[ok]")),
                    .warning => term.bold(term.glyph("!", "[warn]")),
                    .fail => term.red(term.glyph("✗", "[fail]")),
                    .skipped => term.faint(term.glyph("–", "[-]")),
                };
            const title = if (check.status == .skipped) term.faint(check.title) else term.bold(check.title);
            term.println(std.fmt.allocPrint(alloc(), "    {s} {s}  {s}", .{ marker, title, term.text(check.message) }) catch check.message);

            if (verbose and check.evidence.count() > 0) {
                var it = check.evidence.iterator();
                while (it.next()) |entry| {
                    const key_line = std.fmt.allocPrint(alloc(), "{s}:", .{entry.key_ptr.*}) catch entry.key_ptr.*;
                    term.println(std.fmt.allocPrint(alloc(), "        {s} {s}", .{ term.dim(key_line), term.faint(formatValue(entry.value_ptr.*)) }) catch "");
                }
            }

            if (check.status == .warning or check.status == .fail) {
                if (check.remediation) |remediation| {
                    term.println(std.fmt.allocPrint(alloc(), "        {s} {s}", .{ term.dim("Fix:"), term.dim(remediation) }) catch "");
                }
            }
        }
    }

    if (report.planned_repairs.len > 0 and report.repairs.len == 0) {
        const label = if (report.dry_run) "PLANNED REPAIRS (DRY RUN)" else "PLANNED REPAIRS (SKIPPED)";
        term.println("");
        term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.bold(label)}) catch "");
        for (report.planned_repairs) |item| {
            const action_tag = std.fmt.allocPrint(alloc(), "[{s}]", .{item.action}) catch "";
            term.println(std.fmt.allocPrint(alloc(), "    {s} {s}  {s}", .{ term.dim(action_tag), term.bold(item.repair_id), term.text(item.summary) }) catch item.summary);
        }
    }

    if (report.repairs.len > 0) {
        term.println("");
        term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.bold("REPAIRS")}) catch "");
        for (report.repairs) |item| {
            const marker = if (item.applied)
                term.green(term.glyph("✓", "[ok]"))
            else
                term.red(term.glyph("✗", "[fail]"));
            term.println(std.fmt.allocPrint(alloc(), "    {s} {s}  {s}", .{ marker, term.bold(item.repair_id), term.text(item.message) }) catch item.message);
        }
    }

    const s = report.summary;
    term.println(std.fmt.allocPrint(alloc(), "\n  {s} {d} passed, {d} warning(s), {d} failed, {d} skipped ({d} total)\n", .{
        term.dim("SUMMARY"),
        s.passed,
        s.warnings,
        s.failed,
        s.skipped,
        s.total,
    }) catch "");
}

fn upperLabel(category: []const u8) []const u8 {
    const label = doctor.categoryLabel(category);
    const buf = alloc().alloc(u8, label.len) catch return label;
    return std.ascii.upperString(buf[0..label.len], label);
}

fn formatValue(value: std.json.Value) []const u8 {
    switch (value) {
        .string => |s| return s,
        .null => return "null",
        else => {
            var buf = std.ArrayList(u8).init(alloc());
            std.json.stringify(value, .{}, buf.writer()) catch return "null";
            return buf.items;
        },
    }
}

fn osName() []const u8 {
    const builtin = @import("builtin");
    if (builtin.abi == .android) return "android";
    return switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "macos",
        .windows => "windows",
        else => @tagName(builtin.os.tag),
    };
}

fn archName() []const u8 {
    const builtin = @import("builtin");
    return switch (builtin.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        .arm => "arm",
        else => @tagName(builtin.cpu.arch),
    };
}
