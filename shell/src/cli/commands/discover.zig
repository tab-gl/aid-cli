//! cli/commands/discover.zig — command discovery, interactive menu/dashboard,
//! examples, and context-aware suggestions. Port of
//! rust/crates/aid-cli/src/cli/commands/discover.rs.

const std = @import("std");
const main_mod = @import("../../main.zig");
const term = @import("../../term.zig");
const errmod = @import("../../err.zig");
const paths = @import("../../config/paths.zig");
const profiles = @import("../../config/profiles.zig");
const projects = @import("../../config/projects.zig");
const project_config = @import("../../config/project_config.zig");
const ffi = @import("../../ffi.zig");

const alloc = main_mod.a;

pub const CATEGORIES = [_][]const u8{
    "Authentication",
    "Projects",
    "SDK management",
    "API clients",
    "Configuration",
    "Diagnostics",
    "Maintenance",
};

pub const CatalogEntry = struct {
    command: []const u8,
    category: []const u8,
    summary: []const u8,
    usage: []const u8,
    keywords: []const []const u8,
    examples: []const []const u8,
};

pub const CATALOG = [_]CatalogEntry{
    .{
        .command = "login",
        .category = "Authentication",
        .summary = "Sign in to Ace ID using browser OAuth 2.0 + PKCE",
        .usage = "aid login",
        .keywords = &.{ "auth", "signin", "sign-in", "oauth", "pkce", "token", "session" },
        .examples = &.{ "aid login", "aid --profile staging login" },
    },
    .{
        .command = "logout",
        .category = "Authentication",
        .summary = "Delete the saved session tokens for the active profile",
        .usage = "aid logout",
        .keywords = &.{ "auth", "signout", "sign-out", "revoke", "token", "clear" },
        .examples = &.{ "aid logout", "aid --profile staging logout" },
    },
    .{
        .command = "whoami",
        .category = "Authentication",
        .summary = "Display the currently signed-in account",
        .usage = "aid whoami [--json]",
        .keywords = &.{ "auth", "user", "account", "me", "identity", "email" },
        .examples = &.{ "aid whoami", "aid whoami --json" },
    },
    .{
        .command = "test-auth",
        .category = "Authentication",
        .summary = "Verify that the active session is accepted by the issuer",
        .usage = "aid test-auth [--json]",
        .keywords = &.{ "auth", "verify", "check", "session", "token" },
        .examples = &.{ "aid test-auth", "aid test-auth --json" },
    },
    .{
        .command = "setup",
        .category = "Projects",
        .summary = "Detect, configure, and link a project (wizard with --interactive)",
        .usage = "aid setup [--interactive] [--name <n>] [--redirect <uri>] [--force] [--recover]",
        .keywords = &.{ "init", "wizard", "configure", "bootstrap", "onboarding", "recover" },
        .examples = &.{
            "aid setup --interactive",
            "aid setup --name my-app --redirect http://localhost:3000/callback",
            "aid setup --recover --force",
        },
    },
    .{
        .command = "link",
        .category = "Projects",
        .summary = "Link an existing Ace ID application to the current folder",
        .usage = "aid link <app_id> [--client <client_id>] [--force]",
        .keywords = &.{ "project", "connect", "aid.json", "app", "relink" },
        .examples = &.{ "aid link app_123", "aid link app_123 --client cli_456 --force" },
    },
    .{
        .command = "sync",
        .category = "Projects",
        .summary = "Preview or reconcile .aid.json with remote application metadata",
        .usage = "aid sync [<app_id>] [--dry-run] [--json]",
        .keywords = &.{ "project", "pull", "refresh", "diff", "metadata" },
        .examples = &.{ "aid sync --dry-run", "aid sync --json" },
    },
    .{
        .command = "project",
        .category = "Projects",
        .summary = "List, inspect, switch, register, or prune local projects",
        .usage = "aid project <list|current|switch|add|remove|prune>",
        .keywords = &.{ "workspace", "switch", "current", "list", "stale", "prune" },
        .examples = &.{
            "aid project list",
            "aid project switch web-app",
            "cd \"$(aid project switch web-app --print-path)\"",
            "aid project prune --dry-run",
        },
    },
    .{
        .command = "apps",
        .category = "Projects",
        .summary = "Create, list, inspect, update, or delete Ace ID applications",
        .usage = "aid apps <list|create|get|update|delete>",
        .keywords = &.{ "app", "application", "crud", "list", "create" },
        .examples = &.{ "aid apps list --json", "aid apps create --name \"Web Portal\"" },
    },
    .{
        .command = "sdk",
        .category = "SDK management",
        .summary = "Inspect, install, pin, unpin, upgrade, or repair the project SDK",
        .usage = "aid sdk <status|install|pin|unpin|upgrade|repair>",
        .keywords = &.{ "ace-id", "package", "pin", "unpin", "version", "android", "aar", "install" },
        .examples = &.{ "aid sdk status", "aid sdk install 0.2.5", "aid sdk pin 1.1", "aid sdk unpin", "aid sdk repair" },
    },
    .{
        .command = "clients",
        .category = "API clients",
        .summary = "Create, list, inspect, delete, or rotate OAuth clients",
        .usage = "aid clients <list|create|get|delete|rotate-secret>",
        .keywords = &.{ "oauth", "client", "secret", "rotate", "redirect", "public" },
        .examples = &.{
            "aid clients list --json",
            "aid clients create --name web --redirect http://localhost:3000/callback --public",
            "aid clients rotate-secret cli_123",
        },
    },
    .{
        .command = "config",
        .category = "Configuration",
        .summary = "Show, validate, locate configuration, and manage named profiles",
        .usage = "aid config <show|validate|path|profile>",
        .keywords = &.{ "settings", "env", "profile", "profiles", "issuer", "proxy", "validate" },
        .examples = &.{
            "aid config show",
            "aid config validate --json",
            "aid config profile create staging --issuer https://staging.identity.example",
            "aid config profile use staging",
        },
    },
    .{
        .command = "completions",
        .category = "Configuration",
        .summary = "Generate lightweight shell completion scripts",
        .usage = "aid completions <bash|zsh|fish|powershell>",
        .keywords = &.{ "shell", "autocomplete", "bash", "zsh", "fish", "powershell" },
        .examples = &.{
            "aid completions bash > ~/.local/share/bash-completion/completions/aid",
            "aid completions zsh > ~/.zfunc/_aid",
        },
    },
    .{
        .command = "doctor",
        .category = "Diagnostics",
        .summary = "Run read-only health checks, preview repairs, or apply safe fixes",
        .usage = "aid doctor [--offline] [--json] [--fix] [--dry-run] [--report] [--check <cat>]",
        .keywords = &.{ "health", "check", "diagnose", "fix", "repair", "preview", "report" },
        .examples = &.{ "aid doctor --offline", "aid doctor --fix --dry-run", "aid doctor --report" },
    },
    .{
        .command = "network",
        .category = "Diagnostics",
        .summary = "Diagnose DNS, proxy routing, TCP, TLS, and API reachability",
        .usage = "aid network diagnose [--host <url>] [--timeout <ms>] [--json]",
        .keywords = &.{ "dns", "tls", "ssl", "proxy", "tcp", "connectivity", "ping" },
        .examples = &.{ "aid network diagnose", "aid network diagnose --timeout 3000 --json" },
    },
    .{
        .command = "upgrade",
        .category = "Maintenance",
        .summary = "Check, upgrade (stable/next channel), or roll back the CLI binary",
        .usage = "aid upgrade [--check] [--channel stable|next] [--version <v>] [--rollback]",
        .keywords = &.{ "update", "channel", "stable", "next", "rollback", "version" },
        .examples = &.{ "aid upgrade --check", "aid upgrade --channel next --check", "aid upgrade --rollback --yes" },
    },
    .{
        .command = "migrate",
        .category = "Maintenance",
        .summary = "Detect and migrate legacy ace-id-cli / ace-id-sdk installations",
        .usage = "aid migrate [status|apply] [--dry-run] [--yes] [--json]",
        .keywords = &.{ "legacy", "ace-id-cli", "ace-id-sdk", "rename", "upgrade" },
        .examples = &.{ "aid migrate status", "aid migrate apply --dry-run" },
    },
    .{
        .command = "cache",
        .category = "Maintenance",
        .summary = "Inspect or clean cached update metadata and temporary files",
        .usage = "aid cache <status|clean [--update] [--all] [--dry-run]>",
        .keywords = &.{ "clean", "tmp", "disk", "reclaim" },
        .examples = &.{ "aid cache status", "aid cache clean --dry-run" },
    },
    .{
        .command = "search",
        .category = "Maintenance",
        .summary = "Search commands, keywords, and workflow examples",
        .usage = "aid search <keyword> [--json]",
        .keywords = &.{ "find", "lookup", "help", "discover" },
        .examples = &.{ "aid search proxy", "aid search pin --json" },
    },
    .{
        .command = "examples",
        .category = "Maintenance",
        .summary = "Display categorized, copy-ready workflow examples",
        .usage = "aid examples [topic] [--json]",
        .keywords = &.{ "recipes", "guide", "howto", "samples" },
        .examples = &.{ "aid examples", "aid examples sdk" },
    },
    .{
        .command = "menu",
        .category = "Maintenance",
        .summary = "Open the categorized command menu / interactive dashboard",
        .usage = "aid menu",
        .keywords = &.{ "dashboard", "browse", "discover", "interactive" },
        .examples = &.{"aid menu"},
    },
    .{
        .command = "suggest",
        .category = "Configuration",
        .summary = "Print context-aware suggestions for commands, projects, and profiles",
        .usage = "aid suggest [tokens...] [--json]",
        .keywords = &.{ "complete", "completion", "hint", "autocomplete" },
        .examples = &.{ "aid suggest doc", "aid suggest project switch" },
    },
};

pub fn allCommandNames() []const []const u8 {
    var names = std.ArrayList([]const u8).init(alloc());
    for (CATALOG) |entry| names.append(entry.command) catch {};
    names.appendSlice(&.{ "init", "app", "version", "help" }) catch {};
    return names.items;
}

/// Find the closest known command within edit distance 2 (for typo hints).
pub fn closestCommand(input: []const u8) ?[]const u8 {
    const needle = std.mem.trim(u8, input, " \t\r\n");
    if (needle.len == 0) return null;
    var lowered = alloc().dupe(u8, needle) catch @panic("out of memory");
    for (lowered, 0..) |ch, idx| lowered[idx] = std.ascii.toLower(ch);

    var best: ?[]const u8 = null;
    var best_dist: usize = std.math.maxInt(usize);
    const threshold: usize = if (lowered.len <= 3) 1 else 2;
    for (allCommandNames()) |name| {
        const dist = levenshtein(lowered, name);
        if (dist <= threshold and dist < best_dist) {
            best = name;
            best_dist = dist;
        }
    }
    return best;
}

fn levenshtein(a: []const u8, b: []const u8) usize {
    var prev = alloc().alloc(usize, b.len + 1) catch return std.math.maxInt(usize);
    var curr = alloc().alloc(usize, b.len + 1) catch return std.math.maxInt(usize);
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        curr[0] = i + 1;
        for (b, 0..) |cb, j| {
            const cost: usize = if (ca != cb) 1 else 0;
            curr[j + 1] = @min(@min(prev[j + 1] + 1, curr[j] + 1), prev[j] + cost);
        }
        const tmp = prev;
        prev = curr;
        curr = tmp;
    }
    return prev[b.len];
}

// ---- dashboard / menu -------------------------------------------------------

/// True when both stdin and stdout are terminals and interactivity has not
/// been disabled via `--no-interactive`, `--json`, or AIDC_NO_INTERACTIVE.
pub fn isInteractive() bool {
    return !term.isNoInteractive() and !term.isJsonMode() and
        std.io.getStdIn().isTty() and std.io.getStdOut().isTty();
}

fn printStatusStrip() void {
    const config_dir = paths.configDir() catch null;
    const profile = if (config_dir) |dir|
        (profiles.activeNameBestEffort(dir) orelse profiles.DEFAULT_PROFILE_NAME)
    else
        profiles.DEFAULT_PROFILE_NAME;

    var auth_state: []const u8 = "unknown";
    if (config_dir) |dir| {
        const tokens_path = profiles.tokensFileFor(dir, profiles.activeNameBestEffort(dir));
        const status = ffi.tokenStatus();
        if (status.ok()) {
            switch (status.json) {
                .object => |obj| {
                    if (obj.get("state")) |st| {
                        if (st == .string) {
                            if (std.mem.eql(u8, st.string, "valid")) {
                                auth_state = "signed in";
                            } else if (std.mem.eql(u8, st.string, "missing")) {
                                auth_state = "signed out";
                            } else {
                                auth_state = "session issue";
                            }
                        }
                    }
                },
                else => {},
            }
        }
        _ = tokens_path;
    }

    var project_state: []const u8 = "not linked";
    if (projects.currentDir()) |cwd| {
        const file = paths.join(cwd, project_config.CONFIG_FILE);
        if (project_config.read(file, project_config.CONFIG_FILE) catch null) |doc| {
            if (project_config.strField(doc, "app_name") orelse project_config.strField(doc, "app_id")) |v| {
                project_state = v;
            }
        }
    }

    term.println(std.fmt.allocPrint(alloc(), "  {s} {s}   {s} {s}   {s} {s}\n", .{
        term.dim("Profile:"),
        term.bold(profile),
        term.dim("Auth:"),
        term.bold(auth_state),
        term.dim("Project:"),
        term.bold(project_state),
    }) catch "");
}

fn printCategorizedOverview() void {
    for (CATEGORIES) |category| {
        var rows = std.ArrayList(term.CommandRow).init(alloc());
        for (CATALOG) |entry| {
            if (std.mem.eql(u8, entry.category, category)) {
                rows.append(.{ .command = entry.command, .description = entry.summary }) catch {};
            }
        }
        if (rows.items.len == 0) continue;
        var upper = alloc().dupe(u8, category) catch continue;
        for (upper, 0..) |ch, idx| upper[idx] = std.ascii.toUpper(ch);
        term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.dim(upper)}) catch "");
        term.commandList(rows.items);
    }
}

/// Non-interactive dashboard (`aid menu` outside a TTY, `aid` without args).
pub fn runDashboard() error{AidFailure, OutOfMemory}!void {
    if (!isInteractive() or term.isNoInteractive() or term.isQuiet()) {
        @import("../dispatch.zig").printHelp();
        return;
    }
    term.clearScreen();
    term.showBanner(@import("../dispatch.zig").VERSION);
    printStatusStrip();
    printCategorizedOverview();
    // Interactive select is a TUI/UX-pass item; until the select component
    // lands, the dashboard prints its overview and exits (same as Rust's
    // non-interactive branch after clear_screen).
}

/// `aid menu` — banner + status strip + categorized overview.
pub fn runMenu(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    if (argv.len == 1 and (std.mem.eql(u8, argv[0], "--help") or std.mem.eql(u8, argv[0], "-h") or std.mem.eql(u8, argv[0], "help"))) {
        term.println("Usage: aid menu");
        return;
    }
    if (argv.len != 0) {
        errmod.last_error = errmod.withKind(.usage, "Usage: aid menu");
        return error.AidFailure;
    }
    if (isInteractive() and !term.isNoInteractive() and !term.isQuiet()) {
        return runDashboard();
    }
    term.showBanner(@import("../dispatch.zig").VERSION);
    printStatusStrip();
    printCategorizedOverview();
}

// ---- search -----------------------------------------------------------------

fn haystackFor(entry: CatalogEntry) []const u8 {
    var hay = std.ArrayList(u8).init(alloc());
    hay.appendSlice(entry.command) catch {};
    hay.append(' ') catch {};
    hay.appendSlice(entry.category) catch {};
    hay.append(' ') catch {};
    hay.appendSlice(entry.summary) catch {};
    hay.append(' ') catch {};
    for (entry.keywords) |kw| {
        hay.appendSlice(kw) catch {};
        hay.append(' ') catch {};
    }
    for (entry.examples) |ex| {
        hay.appendSlice(ex) catch {};
        hay.append(' ') catch {};
    }
    const items = hay.items;
    for (items, 0..) |ch, idx| items[idx] = std.ascii.toLower(ch);
    return items;
}

/// `aid search <keyword> [--json]`
pub fn runSearch(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid search <keyword> [--json]";
    var terms = std.ArrayList([]const u8).init(alloc());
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
        } else {
            const lowered = alloc().dupe(u8, arg) catch @panic("out of memory");
            for (lowered, 0..) |ch, idx| lowered[idx] = std.ascii.toLower(ch);
            terms.append(lowered) catch {};
        }
    }
    if (terms.items.len == 0) {
        errmod.last_error = errmod.withKind(.usage, usage);
        return error.AidFailure;
    }

    const query = std.mem.join(alloc(), " ", terms.items) catch "";

    var matches = std.ArrayList(CatalogEntry).init(alloc());
    for (CATALOG) |entry| {
        const hay = haystackFor(entry);
        var all = true;
        for (terms.items) |needle| {
            if (std.mem.indexOf(u8, hay, needle) == null) {
                all = false;
                break;
            }
        }
        if (all) matches.append(entry) catch {};
    }

    if (as_json) {
        var items = std.json.Array.init(alloc());
        for (matches.items) |entry| items.append(catalogEntryToJson(entry)) catch {};
        var root = std.json.ObjectMap.init(alloc());
        root.put("schema_version", .{ .integer = 1 }) catch {};
        root.put("query", .{ .string = query }) catch {};
        root.put("matches", std.json.Value{ .array = items }) catch {};
        return term.jsonOutput(std.json.Value{ .object = root });
    }
    if (matches.items.len == 0) {
        return term.info(std.fmt.allocPrint(alloc(), "No commands matched `{s}`. Try `aid menu` or `aid --help`.", .{query}) catch "");
    }
    term.println(std.fmt.allocPrint(alloc(), "\n  {s}", .{term.dim(std.fmt.allocPrint(alloc(), "MATCHES FOR \"{s}\"", .{query}) catch "")}) catch "");
    var rows = std.ArrayList(term.CommandRow).init(alloc());
    for (matches.items) |entry| {
        rows.append(.{ .command = entry.command, .description = entry.summary }) catch {};
    }
    term.commandList(rows.items);
}

fn catalogEntryToJson(entry: CatalogEntry) std.json.Value {
    var obj = std.json.ObjectMap.init(alloc());
    obj.put("command", .{ .string = entry.command }) catch {};
    obj.put("category", .{ .string = entry.category }) catch {};
    obj.put("summary", .{ .string = entry.summary }) catch {};
    obj.put("usage", .{ .string = entry.usage }) catch {};
    var keywords = std.json.Array.init(alloc());
    for (entry.keywords) |kw| keywords.append(.{ .string = kw }) catch {};
    obj.put("keywords", std.json.Value{ .array = keywords }) catch {};
    var examples = std.json.Array.init(alloc());
    for (entry.examples) |ex| examples.append(.{ .string = ex }) catch {};
    obj.put("examples", std.json.Value{ .array = examples }) catch {};
    return std.json.Value{ .object = obj };
}

// ---- examples ---------------------------------------------------------------

/// `aid examples [topic] [--json]`
pub fn runExamples(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    const usage = "Usage: aid examples [topic] [--json]";
    var topic: ?[]const u8 = null;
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
        } else if (topic == null) {
            const lowered = alloc().dupe(u8, arg) catch @panic("out of memory");
            for (lowered, 0..) |ch, idx| lowered[idx] = std.ascii.toLower(ch);
            topic = lowered;
        } else {
            errmod.last_error = errmod.withKind(.usage, std.fmt.allocPrint(alloc(), "Unexpected argument: {s}\n{s}", .{ arg, usage }) catch usage);
            return error.AidFailure;
        }
    }

    var filtered = std.ArrayList(CatalogEntry).init(alloc());
    for (CATALOG) |entry| {
        const keep = blk: {
            const t = topic orelse break :blk true;
            if (containsLower(entry.command, t) or containsLower(entry.category, t)) break :blk true;
            for (entry.keywords) |kw| {
                if (std.mem.indexOf(u8, kw, t) != null) break :blk true;
            }
            break :blk false;
        };
        if (keep) filtered.append(entry) catch {};
    }

    if (as_json) {
        var items = std.json.Array.init(alloc());
        for (filtered.items) |entry| items.append(catalogEntryToJson(entry)) catch {};
        var root = std.json.ObjectMap.init(alloc());
        root.put("schema_version", .{ .integer = 1 }) catch {};
        root.put("topic", if (topic) |t| std.json.Value{ .string = t } else .null) catch {};
        root.put("entries", std.json.Value{ .array = items }) catch {};
        return term.jsonOutput(std.json.Value{ .object = root });
    }
    if (filtered.items.len == 0) {
        return term.info(std.fmt.allocPrint(alloc(), "No examples found for `{s}`. Run `aid examples` to see all workflows.", .{topic orelse ""}) catch "");
    }

    for (CATEGORIES) |category| {
        var upper = alloc().dupe(u8, category) catch continue;
        for (upper, 0..) |ch, idx| upper[idx] = std.ascii.toUpper(ch);
        var found = false;
        for (filtered.items) |entry| {
            if (std.mem.eql(u8, entry.category, category)) found = true;
        }
        if (!found) continue;
        term.println(std.fmt.allocPrint(alloc(), "\n  {s}", .{term.bold(upper)}) catch "");
        for (filtered.items) |entry| {
            if (!std.mem.eql(u8, entry.category, category)) continue;
            term.println(std.fmt.allocPrint(alloc(), "    {s}", .{term.dim(entry.summary)}) catch "");
            for (entry.examples) |ex| {
                term.println(std.fmt.allocPrint(alloc(), "      {s}", .{ex}) catch "");
            }
        }
    }
    term.println("");
}

fn containsLower(hay: []const u8, needle: []const u8) bool {
    const lowered = alloc().dupe(u8, hay) catch return false;
    for (lowered, 0..) |ch, idx| lowered[idx] = std.ascii.toLower(ch);
    return std.mem.indexOf(u8, lowered, needle) != null;
}

// ---- suggest ----------------------------------------------------------------

/// `aid suggest [tokens...] [--json]` — completion-style prefix suggestions
/// (faithful port of compute_suggestions + run_suggest).
pub fn runSuggest(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    var as_json = false;
    var tokens = std.ArrayList([]const u8).init(alloc());
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            term.println("Usage: aid suggest [tokens...] [--json]");
            return;
        } else if (std.mem.eql(u8, arg, "--json")) {
            as_json = true;
        } else {
            tokens.append(arg) catch {};
        }
    }

    const computed = computeSuggestions(tokens.items);
    const prefix = computed.prefix;
    var filtered = std.ArrayList([]const u8).init(alloc());
    for (computed.candidates) |candidate| {
        if (startsWithLower(candidate, prefix)) {
            filtered.append(candidate) catch {};
        }
    }

    if (as_json) {
        var arr = std.json.Array.init(alloc());
        for (filtered.items) |s| arr.append(.{ .string = s }) catch {};
        var root = std.json.ObjectMap.init(alloc());
        root.put("schema_version", .{ .integer = 1 }) catch {};
        root.put("suggestions", std.json.Value{ .array = arr }) catch {};
        return term.jsonOutput(std.json.Value{ .object = root });
    }
    for (filtered.items) |s| term.println(s);
}

fn startsWithLower(hay: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return true;
    if (hay.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(hay[0..prefix.len], prefix);
}

const Suggestions = struct {
    prefix: []const u8,
    candidates: []const []const u8,
};

fn strList(comptime items: []const []const u8) []const []const u8 {
    return items;
}

fn computeSuggestions(tokens: []const []const u8) Suggestions {
    if (tokens.len == 0) {
        return .{ .prefix = "", .candidates = allCommandNames() };
    }
    if (tokens.len == 1) {
        return .{ .prefix = tokens[0], .candidates = allCommandNames() };
    }
    const sub = tokens[1];

    if (std.mem.eql(u8, tokens[0], "project")) {
        if (tokens.len == 2) {
            return .{ .prefix = sub, .candidates = strList(&.{ "list", "current", "switch", "add", "remove", "prune" }) };
        }
        if (std.mem.eql(u8, sub, "switch") or std.mem.eql(u8, sub, "remove") or
            std.mem.eql(u8, sub, "use") or std.mem.eql(u8, sub, "rm"))
        {
            const p = if (tokens.len > 2) tokens[tokens.len - 1] else "";
            var names = std.ArrayList([]const u8).init(alloc());
            const registry = projects.load() catch projects.ProjectRegistry{ .active = null, .projects = std.ArrayList(projects.ProjectEntry).init(alloc()) };
            for (registry.projects.items) |entry| names.append(entry.name) catch {};
            return .{ .prefix = p, .candidates = names.items };
        }
        return .{ .prefix = "", .candidates = &.{} };
    }
    if (std.mem.eql(u8, tokens[0], "config")) {
        if (tokens.len == 2) {
            return .{ .prefix = sub, .candidates = strList(&.{ "show", "validate", "path", "profile" }) };
        }
        if (std.mem.eql(u8, sub, "profile")) {
            if (tokens.len == 3) {
                return .{ .prefix = tokens[2], .candidates = strList(&.{ "list", "create", "use", "delete", "current", "show" }) };
            }
            const profile_sub = tokens[2];
            if (std.mem.eql(u8, profile_sub, "use") or std.mem.eql(u8, profile_sub, "delete") or
                std.mem.eql(u8, profile_sub, "show"))
            {
                const p = if (tokens.len > 3) tokens[tokens.len - 1] else "";
                var names = std.ArrayList([]const u8).init(alloc());
                names.append("default") catch {};
                const store = profiles.load() catch profiles.defaultStore();
                var it = store.profiles.iterator();
                while (it.next()) |entry| names.append(entry.key_ptr.*) catch {};
                return .{ .prefix = p, .candidates = names.items };
            }
            return .{ .prefix = "", .candidates = &.{} };
        }
        return .{ .prefix = "", .candidates = &.{} };
    }
    if (std.mem.eql(u8, tokens[0], "sdk")) {
        if (tokens.len == 2) {
            return .{ .prefix = sub, .candidates = strList(&.{ "status", "install", "pin", "unpin", "upgrade", "update", "repair" }) };
        }
        if (std.mem.eql(u8, sub, "install") or std.mem.eql(u8, sub, "pin")) {
            const p = if (tokens.len > 2) tokens[tokens.len - 1] else "";
            var versions = std.ArrayList([]const u8).init(alloc());
            versions.append(@import("../../sdk/mod.zig").ANDROID_SDK_RELEASE) catch {};
            if (projects.currentDir()) |cwd| {
                const status = @import("../../sdk/mod.zig").inspectStatus(cwd) catch null;
                if (status) |st| {
                    if (st.installed_version) |v| {
                        if (!containsStr(versions.items, v)) versions.append(v) catch {};
                    }
                    if (st.pinned_version) |v| {
                        if (!containsStr(versions.items, v)) versions.append(v) catch {};
                    }
                }
            }
            return .{ .prefix = p, .candidates = versions.items };
        }
        return .{ .prefix = "", .candidates = &.{} };
    }
    if (std.mem.eql(u8, tokens[0], "doctor") and std.mem.eql(u8, sub, "--check")) {
        const p = if (tokens.len > 2) tokens[tokens.len - 1] else "";
        return .{ .prefix = p, .candidates = @import("../../doctor/mod.zig").CATEGORY_NAMES[0..] };
    }
    if (std.mem.eql(u8, tokens[0], "network") and tokens.len == 2) {
        return .{ .prefix = sub, .candidates = strList(&.{"diagnose"}) };
    }
    if (std.mem.eql(u8, tokens[0], "migrate") and tokens.len == 2) {
        return .{ .prefix = sub, .candidates = strList(&.{ "status", "apply" }) };
    }
    if (std.mem.eql(u8, tokens[0], "cache") and tokens.len == 2) {
        return .{ .prefix = sub, .candidates = strList(&.{ "status", "clean" }) };
    }
    if (std.mem.eql(u8, tokens[0], "completions") and tokens.len == 2) {
        return .{ .prefix = sub, .candidates = strList(&.{ "bash", "zsh", "fish", "powershell" }) };
    }
    if (std.mem.eql(u8, tokens[0], "upgrade") and std.mem.eql(u8, sub, "--channel")) {
        const p = if (tokens.len > 2) tokens[tokens.len - 1] else "";
        return .{ .prefix = p, .candidates = strList(&.{ "stable", "next" }) };
    }
    return .{ .prefix = "", .candidates = &.{} };
}

fn containsStr(hay: []const []const u8, needle: []const u8) bool {
    for (hay) |h| {
        if (std.mem.eql(u8, h, needle)) return true;
    }
    return false;
}

// ---- tests ------------------------------------------------------------------

test "closest command finds typos" {
    try std.testing.expectEqualStrings("doctor", closestCommand("doctorr").?);
    try std.testing.expectEqualStrings("apps", closestCommand("aps").?);
    try std.testing.expect(closestCommand("zzzzzzzz") == null);
    try std.testing.expect(closestCommand("") == null);
}

test "levenshtein basics" {
    try std.testing.expectEqual(@as(usize, 0), levenshtein("same", "same"));
    try std.testing.expectEqual(@as(usize, 1), levenshtein("cat", "cap"));
    try std.testing.expectEqual(@as(usize, 3), levenshtein("kitten", "sitting"));
}
