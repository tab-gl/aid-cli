//! doctor/mod.zig — `aid doctor`: modular environment, configuration, auth,
//! network, project and SDK diagnostics.
//!
//! Port of aid-cli doctor/{mod,engine,report,repair,checks/*}. Strictly
//! read-only by default: without `--fix` it never creates directories,
//! adjusts permissions, writes caches, refreshes tokens, or clears stored
//! sessions.
//!
//! Known deviation (documented for the parity report): the read-only /me
//! probe runs through the core `PROBE:GET` convention, which — unlike the
//! Rust probe — attaches the token via the core token store and reports 401
//! without clearing. The Rust probe never refreshes; the FFI probe loads a
//! locally-valid non-expired token and never refreshes either, matching
//! everywhere the Rust probe proceeds past its skip gates.

const std = @import("std");
const main_mod = @import("../main.zig");
const term = @import("../term.zig");
const errmod = @import("../err.zig");
const args_mod = @import("../cli/args.zig");
const dispatch = @import("../cli/dispatch.zig");
const context_mod = @import("context.zig");
const engine_mod = @import("engine.zig");
const report_mod = @import("report.zig");

const CommandRow = term.CommandRow;

const alloc = main_mod.a;
pub const VERSION = dispatch.VERSION;

/// Canonical diagnostic categories in engine order (doctor::Category::ALL).
pub const CATEGORY_NAMES = [_][]const u8{
    "environment", "installation", "auth", "network", "project",
    "sdk",         "filesystem",   "configuration", "updates",
};

pub const SCHEMA_VERSION: u32 = 1;

pub const USAGE =
    "Usage: aid doctor [--verbose] [--json] [--fix] [--dry-run] [--yes] [--offline] [--report] [--check <category>...]";

pub const OPTIONS = [_]args_mod.Opt{
    args_mod.flag("verbose", null),
    args_mod.flag("json", null),
    args_mod.flag("fix", null),
    args_mod.flag("dry-run", null),
    args_mod.flag("yes", 'y'),
    args_mod.flag("offline", null),
    args_mod.flag("report", null),
    args_mod.multi("check", null),
    args_mod.flag("help", 'h'),
};

pub const STATUS_LABELS = [_][]const u8{ "pass", "warning", "fail", "skipped" };
pub const SEVERITY_LABELS = [_][]const u8{ "info", "warning", "error" };

pub const Status = enum(u8) { pass = 0, warning = 1, fail = 2, skipped = 3 };
pub const Severity = enum(u8) { info = 0, warning = 1, err = 2 };

pub fn statusLabel(s: Status) []const u8 {
    return STATUS_LABELS[@intFromEnum(s)];
}

pub fn severityLabel(s: Severity) []const u8 {
    return SEVERITY_LABELS[@intFromEnum(s)];
}

/// Human label for a canonical category name (doctor::Category::label).
pub fn categoryLabel(canonical: []const u8) []const u8 {
    const pairs = [_]struct { name: []const u8, label: []const u8 }{
        .{ .name = "environment", .label = "Environment" },
        .{ .name = "installation", .label = "Installation" },
        .{ .name = "auth", .label = "Authentication" },
        .{ .name = "network", .label = "Network" },
        .{ .name = "project", .label = "Project" },
        .{ .name = "sdk", .label = "SDK" },
        .{ .name = "filesystem", .label = "Filesystem" },
        .{ .name = "configuration", .label = "Configuration" },
        .{ .name = "updates", .label = "Updates" },
    };
    for (pairs) |pair| {
        if (std.mem.eql(u8, canonical, pair.name)) return pair.label;
    }
    return canonical;
}

/// Parse a category name (doctor::Category::parse).
pub fn parseCategory(raw: []const u8) ?[]const u8 {
    var buf: [64]u8 = undefined;
    if (raw.len >= buf.len) return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len >= buf.len) return null;
    const lowered = std.ascii.lowerString(buf[0..trimmed.len], trimmed);
    const pairs = [_]struct { names: []const []const u8, canonical: []const u8 }{
        .{ .names = &.{ "environment", "env" }, .canonical = "environment" },
        .{ .names = &.{ "installation", "install" }, .canonical = "installation" },
        .{ .names = &.{ "auth", "authentication" }, .canonical = "auth" },
        .{ .names = &.{ "network", "net" }, .canonical = "network" },
        .{ .names = &.{"project"}, .canonical = "project" },
        .{ .names = &.{"sdk"}, .canonical = "sdk" },
        .{ .names = &.{ "filesystem", "fs" }, .canonical = "filesystem" },
        .{ .names = &.{ "configuration", "config" }, .canonical = "configuration" },
        .{ .names = &.{ "updates", "update" }, .canonical = "updates" },
    };
    for (pairs) |pair| {
        for (pair.names) |name| {
            if (std.mem.eql(u8, lowered, name)) return pair.canonical;
        }
    }
    return null;
}

pub fn validList() []const u8 {
    return joinCategories();
}

fn joinCategories() []const u8 {
    return std.mem.join(alloc(), ", ", &CATEGORY_NAMES) catch "";
}

/// One diagnostic outcome. Evidence keys serialize in insertion order
/// (serde_json preserve_order parity); build with evidenceString/Bool/Int.
pub const CheckResult = struct {
    id: []const u8,
    category: []const u8,
    title: []const u8,
    status: Status,
    severity: Severity,
    message: []const u8,
    evidence: std.json.ObjectMap,
    remediation: ?[]const u8 = null,
    repairable: bool = false,
    repair_id: ?[]const u8 = null,

    pub fn pass(id: []const u8, category: []const u8, title: []const u8, message: []const u8) CheckResult {
        return .{ .id = id, .category = category, .title = title, .status = .pass, .severity = .info, .message = message, .evidence = std.json.ObjectMap.init(alloc()) };
    }

    pub fn warning(id: []const u8, category: []const u8, title: []const u8, message: []const u8) CheckResult {
        return .{ .id = id, .category = category, .title = title, .status = .warning, .severity = .warning, .message = message, .evidence = std.json.ObjectMap.init(alloc()) };
    }

    pub fn fail(id: []const u8, category: []const u8, title: []const u8, message: []const u8) CheckResult {
        return .{ .id = id, .category = category, .title = title, .status = .fail, .severity = .err, .message = message, .evidence = std.json.ObjectMap.init(alloc()) };
    }

    pub fn skipped(id: []const u8, category: []const u8, title: []const u8, message: []const u8) CheckResult {
        return .{ .id = id, .category = category, .title = title, .status = .skipped, .severity = .info, .message = message, .evidence = std.json.ObjectMap.init(alloc()) };
    }

    pub fn putEvidence(self: *CheckResult, key: []const u8, value: std.json.Value) void {
        self.evidence.put(key, value) catch {};
    }

    pub fn putRepair(self: *CheckResult, repair_id: []const u8) void {
        self.repairable = true;
        self.repair_id = repair_id;
    }
};

pub const PlannedRepair = struct {
    repair_id: []const u8,
    check_id: []const u8,
    target: []const u8,
    action: []const u8,
    summary: []const u8,
};

pub const RepairResult = struct {
    repair_id: []const u8,
    check_id: []const u8,
    applied: bool,
    message: []const u8,
};

pub const Summary = struct {
    total: usize = 0,
    passed: usize = 0,
    warnings: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,

    pub fn fromChecks(checks: []const CheckResult) Summary {
        var summary = Summary{ .total = checks.len };
        for (checks) |check| {
            switch (check.status) {
                .pass => summary.passed += 1,
                .warning => summary.warnings += 1,
                .fail => summary.failed += 1,
                .skipped => summary.skipped += 1,
            }
        }
        return summary;
    }
};

pub const DoctorReport = struct {
    schema_version: u32,
    cli_version: []const u8,
    generated_at: []const u8,
    offline: bool,
    dry_run: bool,
    profile: []const u8,
    categories: []const []const u8,
    summary: Summary,
    checks: []CheckResult,
    planned_repairs: []PlannedRepair,
    repairs: []RepairResult,

    pub fn hasErrors(self: DoctorReport) bool {
        if (self.summary.failed > 0) return true;
        for (self.checks) |check| {
            if (check.severity == .err) return true;
        }
        return false;
    }
};

pub const DoctorOptions = struct {
    verbose: bool,
    json: bool,
    fix: bool,
    dry_run: bool,
    assume_yes: bool,
    offline: bool,
    report: bool,
    categories: []const []const u8,
};

pub const DoctorContext = context_mod.DoctorContext;

/// CLI entrypoint for `aid doctor`.
pub fn run(argv: []const []const u8) error{AidFailure}!void {
    const parsed = switch (args_mod.parse(argv, &OPTIONS)) {
        .ok => |p| p,
        .err => {
            // Rust parity: args::parse(...).map_err(|_| AidError::new(USAGE)).
            errmod.last_error = errmod.newError(USAGE);
            return error.AidFailure;
        },
    };
    if (parsed.getFlag("help")) {
        printHelp();
        return;
    }
    if (parsed.positionals.items.len != 0) {
        errmod.last_error = errmod.newError(USAGE);
        return error.AidFailure;
    }

    const categories = try resolveCategories(parsed.getValues("check"));
    const options = DoctorOptions{
        .verbose = parsed.getFlag("verbose") or term.isVerbose(),
        .json = parsed.getFlag("json"),
        .fix = parsed.getFlag("fix"),
        .dry_run = parsed.getFlag("dry-run"),
        .assume_yes = parsed.getFlag("yes"),
        .offline = parsed.getFlag("offline"),
        .report = parsed.getFlag("report"),
        .categories = categories,
    };

    const ctx = DoctorContext.fromProcess(options.offline) catch {
        return error.AidFailure;
    };
    const report = engine_mod.run(&ctx, &options);

    if (options.json) {
        report_mod.printJson(&report);
    } else if (options.report) {
        report_mod.printCopyableReport(&report);
    } else {
        report_mod.printHuman(&report, options.verbose);
    }

    if (report.hasErrors()) {
        errmod.last_error = errmod.silentError();
        return error.AidFailure;
    }
}

/// Port of resolve_categories: split on commas, parse, dedupe, keep order.
pub fn resolveCategories(raw_values: []const []const u8) error{AidFailure}![]const []const u8 {
    if (raw_values.len == 0) {
        return alloc().dupe([]const u8, &CATEGORY_NAMES) catch &CATEGORY_NAMES;
    }
    var selected = std.ArrayList([]const u8).init(alloc());
    for (raw_values) |entry| {
        var parts = std.mem.splitScalar(u8, entry, ',');
        while (parts.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t");
            if (trimmed.len == 0) continue;
            const category = parseCategory(trimmed) orelse {
                errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "Unknown doctor category: {s}. Valid categories: {s}.", .{ trimmed, validList() }) catch "Unknown doctor category.");
                return error.AidFailure;
            };
            var seen = false;
            for (selected.items) |existing| {
                if (std.mem.eql(u8, existing, category)) seen = true;
            }
            if (!seen) selected.append(category) catch @panic("out of memory");
        }
    }
    if (selected.items.len == 0) {
        errmod.last_error = errmod.newError(std.fmt.allocPrint(alloc(), "No valid doctor categories supplied. Valid categories: {s}.", .{validList()}) catch "No valid doctor categories supplied.");
        return error.AidFailure;
    }
    return selected.items;
}

pub fn printHelp() void {
    term.clearScreen();
    term.showBanner(VERSION);
    term.usage(
        \\
        \\USAGE
        \\
        \\  aid doctor [options]
        \\
        \\Inspect environment, installation, authentication, network, project, SDK,
        \\filesystem, configuration, and update health. Read-only by default.
        \\
        \\OPTIONS
        \\
    );
    term.commandList(&.{
        CommandRow{ .command = "--verbose", .description = "Show detailed evidence for every check" },
        CommandRow{ .command = "--json", .description = "Emit machine-readable JSON (schema_version: 1)" },
        CommandRow{ .command = "--fix", .description = "Apply safe, reversible local repairs" },
        CommandRow{ .command = "--dry-run", .description = "Preview planned repairs without modifying files" },
        CommandRow{ .command = "-y, --yes", .description = "Apply planned repairs without prompting" },
        CommandRow{ .command = "--report", .description = "Print a secret-safe Markdown diagnostic report" },
        CommandRow{ .command = "--offline", .description = "Skip checks that require network access" },
        CommandRow{ .command = "--check <category>", .description = "Run only one or more categories (repeatable or comma-separated)" },
        CommandRow{ .command = "-h, --help", .description = "Show this message" },
    });
    term.usage(std.fmt.allocPrint(alloc(), "CATEGORIES\n\n  {s}", .{validList()}) catch "CATEGORIES");
}

test "parses categories" {
    try std.testing.expectEqualStrings("environment", parseCategory("ENV").?);
    try std.testing.expectEqualStrings("filesystem", parseCategory("fs").?);
    try std.testing.expectEqualStrings("updates", parseCategory("update").?);
    try std.testing.expect(parseCategory("nope") == null);
}

test "resolve categories dedupes and rejects unknown" {
    const resolved = try resolveCategories(&.{ "auth,network", "auth" });
    try std.testing.expectEqual(@as(usize, 2), resolved.len);
    try std.testing.expectEqualStrings("auth", resolved[0]);
    try std.testing.expectEqualStrings("network", resolved[1]);

    const rejected: ?[]const []const u8 = resolveCategories(&.{"bogus"}) catch null;
    try std.testing.expect(rejected == null);
    if (errmod.last_error) |le| {
        try std.testing.expect(std.mem.startsWith(u8, le.message, "Unknown doctor category: bogus."));
    } else {
        return error.TestExpectedEqual;
    }

    const all = try resolveCategories(&.{});
    try std.testing.expectEqual(@as(usize, 9), all.len);
}

test "warnings alone do not trigger error exit" {
    var checks = std.ArrayList(CheckResult).init(alloc());
    try checks.append(CheckResult.pass("a", "environment", "A", "ok"));
    try checks.append(CheckResult.warning("b", "auth", "B", "not signed in"));
    try checks.append(CheckResult.skipped("c", "network", "C", "offline"));
    const report = DoctorReport{
        .schema_version = SCHEMA_VERSION,
        .cli_version = "2.1.0",
        .generated_at = "2026-12-15T00:00:00.000Z",
        .offline = true,
        .dry_run = false,
        .profile = "default",
        .categories = &.{ "environment", "auth", "network" },
        .summary = Summary.fromChecks(checks.items),
        .checks = checks.items,
        .planned_repairs = &.{},
        .repairs = &.{},
    };
    try std.testing.expect(!report.hasErrors());
    try std.testing.expectEqual(@as(usize, 1), report.summary.passed);
    try std.testing.expectEqual(@as(usize, 1), report.summary.warnings);
    try std.testing.expectEqual(@as(usize, 1), report.summary.skipped);
    try std.testing.expectEqual(@as(usize, 0), report.summary.failed);
}
