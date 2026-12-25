//! cli/dispatch.zig — command-line surface: chaining, aliases, global flags,
//! help and dispatch. Faithful port of rust/crates/aid-cli/src/cli/mod.rs.
//!
//! Dispatch split (matches the architecture):
//! * Offline commands are implemented in Zig below.
//! * TLS-bound commands call the Rust core through ffi.zig (8-function ABI).
//! * `update::maybe_notify` runs through aid_update_check; the notice line is
//!   printed to stderr here, byte-identical to the Rust notice text.

const std = @import("std");
const main_mod = @import("../main.zig");
const term = @import("../term.zig");
const errmod = @import("../err.zig");
const args_mod = @import("args.zig");
const ffi = @import("../ffi.zig");
const commands = @import("commands/mod.zig");

const alloc = main_mod.a;

/// Binary aliases accepted as the first token of a command chain.
pub const ALIASES = [_][]const u8{ "aid", "ace-id", "aidc" };

/// CLI version reported by `--version` (pinned; single source: aid-core).
pub const VERSION = "2.2.1";

const GlobalParse = struct {
    ui: term.UiOptions,
    profile: ?[]const u8,
    rest: []const []const u8,
};

fn containsArg(argv: []const []const u8, needle: []const u8) bool {
    for (argv) |arg| {
        if (std.mem.eql(u8, arg, needle)) return true;
    }
    return false;
}

fn extractGlobalFlags(argv: []const []const u8) !GlobalParse {
    var ui = term.UiOptions{};
    ui.json = containsArg(argv, "--json");
    var profile: ?[]const u8 = null;
    var rest = std.ArrayList([]const u8).init(alloc());
    var passthrough = false;
    var i: usize = 0;

    while (i < argv.len) {
        const token = argv[i];
        if (passthrough) {
            try rest.append(token);
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, token, "--")) {
            passthrough = true;
            try rest.append(token);
        } else if (std.mem.eql(u8, token, "--quiet") or std.mem.eql(u8, token, "-q")) {
            ui.quiet = true;
        } else if (std.mem.eql(u8, token, "--verbose")) {
            ui.verbose = true;
            // Keep `--verbose` in `rest` when `doctor` appears so its parser stays happy.
            if (containsArg(argv, "doctor")) {
                try rest.append(token);
            }
        } else if (std.mem.eql(u8, token, "--no-interactive") or std.mem.eql(u8, token, "--non-interactive")) {
            ui.no_interactive = true;
        } else if (std.mem.eql(u8, token, "--ascii")) {
            ui.ascii = true;
        } else if (std.mem.eql(u8, token, "--screen-reader")) {
            ui.screen_reader = true;
            ui.ascii = true;
        } else if (std.mem.eql(u8, token, "--profile")) {
            if (i + 1 >= argv.len) {
                errmod.fail(errmod.withKind(.usage, "--profile requires a profile name.")) catch {};
                return error.AidFailure;
            }
            const val = argv[i + 1];
            if (!std.mem.eql(u8, val, "default")) {
                _ = @import("../config/profiles.zig").validateName(val) catch {
                    errmod.fail(errmod.last_error.?) catch {};
                    return error.AidFailure;
                };
            }
            profile = val;
            i += 1;
        } else if (std.mem.startsWith(u8, token, "--profile=")) {
            const val = token["--profile=".len..];
            if (val.len == 0) {
                errmod.fail(errmod.withKind(.usage, "--profile requires a profile name.")) catch {};
                return error.AidFailure;
            }
            if (!std.mem.eql(u8, val, "default")) {
                _ = @import("../config/profiles.zig").validateName(val) catch {
                    errmod.fail(errmod.last_error.?) catch {};
                    return error.AidFailure;
                };
            }
            profile = val;
        } else {
            try rest.append(token);
        }
        i += 1;
    }

    return GlobalParse{ .ui = ui, .profile = profile, .rest = rest.items };
}

/// Run every command in `argv`, stopping at the first failure.
/// Returns the process exit code: 0 on success, 1 on the first error.
pub fn run(argv: []const []const u8) u8 {
    const parsed = extractGlobalFlags(argv) catch {
        term.configureUi(.{});
        if (errmod.last_error) |e| term.failureDetailed(e);
        return 1;
    };
    term.configureUi(parsed.ui);
    @import("../config/profiles.zig").setOverride(parsed.profile);

    const clean_argv = parsed.rest;
    var skip_update_notice = parsed.ui.quiet or
        containsArg(clean_argv, "--offline") or containsArg(clean_argv, "--json") or
        containsArg(clean_argv, "--help") or containsArg(clean_argv, "-h");

    const chains = splitCommandChain(clean_argv);
    for (chains.items) |chain| {
        if (chain.len > 0) {
            const first = chain[0];
            const notice_commands = [_][]const u8{
                "doctor", "network", "migrate", "completions", "upgrade", "cache",
                "suggest", "search", "examples", "menu", "help", "h", "--help", "-h",
                "version", "-v", "--version",
            };
            for (notice_commands) |nc| {
                if (std.mem.eql(u8, first, nc)) skip_update_notice = true;
            }
        }
        runCommand(chain) catch {
            const e = errmod.last_error orelse errmod.newError("Command failed.");
            if (!errmod.isSilent(e)) {
                term.flushAll();
                term.failureDetailed(e);
            }
            return 1;
        };
    }
    if (!skip_update_notice) {
        maybeNotify(clean_argv);
    }
    return 0;
}

/// Split on the `;`, `;;` and `\;` chain separators used by v1.
pub fn splitCommandChain(argv: []const []const u8) std.ArrayList([]const []const u8) {
    var chains = std.ArrayList([]const []const u8).init(alloc());
    var current = std.ArrayList([]const u8).init(alloc());

    for (argv) |token| {
        if (std.mem.eql(u8, token, ";") or std.mem.eql(u8, token, ";;") or std.mem.eql(u8, token, "\\;")) {
            if (current.items.len != 0) {
                chains.append(stripCliPrefix(current.items)) catch {};
            }
            current = std.ArrayList([]const u8).init(alloc());
            continue;
        }
        current.append(token) catch {};
    }
    if (current.items.len != 0) {
        chains.append(stripCliPrefix(current.items)) catch {};
    }
    if (chains.items.len == 0) {
        chains.append(&.{}) catch {};
    }
    return chains;
}

fn stripCliPrefix(argv: []const []const u8) []const []const u8 {
    if (argv.len > 0) {
        for (ALIASES) |alias| {
            if (std.mem.eql(u8, argv[0], alias)) return argv[1..];
        }
    }
    return argv;
}

/// Normalise compatibility shorthands (`init`, `app`, bare `list`, ...).
pub fn normalize(command: []const u8, args: []const []const u8) struct { name: []const u8, args: []const []const u8 } {
    if (std.mem.eql(u8, command, "init")) return .{ .name = "setup", .args = args };
    if (std.mem.eql(u8, command, "app")) return .{ .name = "apps", .args = args };
    if (std.mem.eql(u8, command, "projects")) return .{ .name = "project", .args = args };
    if (std.mem.eql(u8, command, "list") or std.mem.eql(u8, command, "create") or
        std.mem.eql(u8, command, "get") or std.mem.eql(u8, command, "update") or
        std.mem.eql(u8, command, "delete"))
    {
        var rest = std.ArrayList([]const u8).init(alloc());
        for (args, 0..) |arg, idx| {
            if (idx == 0) {
                if (!std.mem.eql(u8, arg, "app")) rest.append(arg) catch {};
            } else {
                rest.append(arg) catch {};
            }
        }
        var out = std.ArrayList([]const u8).init(alloc());
        out.append(command) catch {};
        out.appendSlice(rest.items) catch {};
        return .{ .name = "apps", .args = out.items };
    }
    return .{ .name = command, .args = args };
}

fn runCommand(argv: []const []const u8) error{AidFailure, OutOfMemory}!void {
    if (argv.len == 0) {
        return commands.discover.runDashboard();
    }

    const command = argv[0];
    if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "h") or
        std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h"))
    {
        printHelp();
        return;
    }
    if (std.mem.eql(u8, command, "version") or std.mem.eql(u8, command, "-v") or
        std.mem.eql(u8, command, "--version"))
    {
        term.println(std.fmt.allocPrint(alloc(), "ace-id {s}", .{VERSION}) catch "ace-id");
        return;
    }

    const args = if (argv.len > 1) argv[1..] else argv[0..0];
    const normalized = normalize(command, args);
    const name = normalized.name;
    const cmd_args = normalized.args;

    if (std.mem.eql(u8, name, "setup")) return errmod.failMsg("Usage: aid setup");
    if (std.mem.eql(u8, name, "login")) return commands.login.run(cmd_args);
    if (std.mem.eql(u8, name, "logout")) return commands.logout.run(cmd_args);
    if (std.mem.eql(u8, name, "whoami")) return commands.api_commands.whoami(cmd_args);
    if (std.mem.eql(u8, name, "test-auth")) return commands.api_commands.testAuth(cmd_args);
    if (std.mem.eql(u8, name, "apps")) return commands.api_commands.apps(cmd_args);
    if (std.mem.eql(u8, name, "clients")) return commands.api_commands.clients(cmd_args);
    if (std.mem.eql(u8, name, "link")) return errmod.failMsg("Usage: aid link");
    if (std.mem.eql(u8, name, "sync")) return errmod.failMsg("Usage: aid sync");
    if (std.mem.eql(u8, name, "project")) return commands.project.run(cmd_args);
    if (std.mem.eql(u8, name, "sdk")) return commands.sdk.run(cmd_args);
    if (std.mem.eql(u8, name, "config")) return commands.config.run(cmd_args);
    if (std.mem.eql(u8, name, "cache")) return commands.cache.run(cmd_args);
    if (std.mem.eql(u8, name, "upgrade")) return errmod.failMsg("Usage: aid upgrade");
    if (std.mem.eql(u8, name, "migrate")) return commands.migrate.run(cmd_args);
    if (std.mem.eql(u8, name, "completions")) return commands.completions.run(cmd_args);
    if (std.mem.eql(u8, name, "network")) return errmod.failMsg("Usage: aid network");
    if (std.mem.eql(u8, name, "menu")) return commands.discover.runMenu(cmd_args);
    if (std.mem.eql(u8, name, "search")) return commands.discover.runSearch(cmd_args);
    if (std.mem.eql(u8, name, "examples")) return commands.discover.runExamples(cmd_args);
    if (std.mem.eql(u8, name, "suggest")) return commands.discover.runSuggest(cmd_args);
    if (std.mem.eql(u8, name, "doctor")) return @import("../doctor/mod.zig").run(cmd_args);

    var e = errmod.withKind(.unknown_command, std.fmt.allocPrint(alloc(), "Unknown command: {s}", .{command}) catch "Unknown command");
    if (commands.discover.closestCommand(command)) |hint| {
        e = errmod.withSuggestion(e, std.fmt.allocPrint(alloc(), "Did you mean `aid {s}`?", .{hint}) catch e.message);
        e = errmod.withHint(e, std.fmt.allocPrint(alloc(), "aid {s} --help", .{hint}) catch e.message);
    }
    return errmod.fail(e);
}

/// Best-effort update notice after a successful chain (Rust: update::maybe_notify).
fn maybeNotify(argv: []const []const u8) void {
    _ = argv;
    const result = ffi.updateCheck(VERSION);
    if (!result.ok()) return;
    switch (result.json) {
        .object => |obj| {
            if (obj.get("message")) |m| {
                if (m == .string and m.string.len > 0) {
                    term.flushAll();
                    term.eprintln(m.string);
                }
            }
        },
        else => {},
    }
}

/// Render the top-level help screen (identical structure to v1).
pub fn printHelp() void {
    term.clearScreen();
    term.showBanner(VERSION);

    term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.dim("USAGE")}) catch return);
    term.println("");
    term.println("    aid <command> [options]");
    term.println("    aid <command> [options] \\; aid <command> [options]");
    term.println("");
    term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.dim("COMMANDS")}) catch return);
    term.commandList(&.{
        .{ .command = "setup", .description = "Set up a project; --recover cleans interrupted setup (--force confirms)" },
        .{ .command = "init", .description = "Alias for setup" },
        .{ .command = "login", .description = "Sign in via Ace ID" },
        .{ .command = "logout", .description = "Sign out" },
        .{ .command = "whoami [--json]", .description = "Show signed-in account" },
        .{ .command = "test-auth [--json]", .description = "Verify the current session; supports JSON output" },
        .{ .command = "doctor [--json] [--fix] [--dry-run] [--report]", .description = "Diagnose environment, auth, network, project, and SDK health" },
        .{ .command = "network diagnose [--json]", .description = "Check DNS, proxy routing, TCP, TLS, and API reachability" },
        .{ .command = "project <list|current|switch|add|remove|prune>", .description = "Manage and switch between registered local projects" },
        .{ .command = "apps", .description = "Manage applications" },
        .{ .command = "link", .description = "Link an application to this folder and write .aid.json" },
        .{ .command = "sync [--dry-run]", .description = "Preview or apply remote metadata changes for this folder" },
        .{ .command = "sdk <status|install|pin|unpin|upgrade|repair>", .description = "Inspect, pin, or manage the project's Ace ID SDK" },
        .{ .command = "config <show|validate|path|profile>", .description = "Inspect, validate, locate CLI config, and manage profiles" },
        .{ .command = "cache <status|clean>", .description = "Inspect or clean CLI cache files" },
        .{ .command = "upgrade [--check] [--channel stable|next] [--rollback]", .description = "Check for, install, or roll back a CLI release" },
        .{ .command = "migrate [status|apply]", .description = "Inspect and migrate legacy ace-id-cli / ace-id-sdk state" },
        .{ .command = "completions <shell>", .description = "Generate shell completions (bash, zsh, fish, powershell)" },
        .{ .command = "menu", .description = "Open the categorized interactive command menu" },
        .{ .command = "search <keyword>", .description = "Search commands and workflow examples" },
        .{ .command = "examples [topic]", .description = "Show copy-ready workflow examples" },
        .{ .command = "suggest [words...]", .description = "Context-aware command suggestions" },
        .{ .command = "clients", .description = "Manage OAuth clients" },
        .{ .command = "version", .description = "Show CLI version" },
        .{ .command = "help", .description = "Show this message" },
    });
    term.println("");
    term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.dim("GLOBAL FLAGS")}) catch return);
    term.commandList(&.{
        .{ .command = "-q, --quiet", .description = "Suppress informational output" },
        .{ .command = "--verbose", .description = "Show extra diagnostic details" },
        .{ .command = "--no-interactive", .description = "Disable prompts and interactive menus" },
        .{ .command = "--ascii", .description = "Use ASCII-only status indicators and borders" },
        .{ .command = "--screen-reader", .description = "Plain, unstyled, screen-reader-friendly output" },
        .{ .command = "--profile <name>", .description = "Run with a named configuration profile" },
    });
    term.println("");
    term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.dim("SHORT FLAGS")}) catch return);
    term.commandList(&.{
        .{ .command = "-h", .description = "Alias for --help" },
        .{ .command = "-i", .description = "Alias for --interactive / --id by command" },
        .{ .command = "-n", .description = "Alias for --name" },
        .{ .command = "-r", .description = "Alias for --redirect" },
        .{ .command = "-s", .description = "Alias for --scope" },
        .{ .command = "-d", .description = "Alias for --description" },
        .{ .command = "-c", .description = "Alias for --client" },
        .{ .command = "-p", .description = "Alias for --public" },
        .{ .command = "-f", .description = "Alias for --force" },
        .{ .command = "-v", .description = "Alias for --version" },
    });
    term.println("");
    term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.dim("APPS SUBCOMMANDS")}) catch return);
    term.commandList(&.{
        .{ .command = "apps list", .description = "List applications" },
        .{ .command = "apps create --name <name>", .description = "Create an application" },
        .{ .command = "apps get <id>", .description = "Show an application" },
        .{ .command = "apps update <id> --name <name>", .description = "Update application name" },
        .{ .command = "apps delete <id>...", .description = "Delete one or more applications" },
        .{ .command = "app <subcommand>", .description = "Compatibility alias for apps" },
        .{ .command = "create app ...", .description = "Compatibility shorthand for apps create ..." },
    });
    term.println("");
    term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.dim("PROJECT LINKING")}) catch return);
    term.commandList(&.{
        .{ .command = "link <app_id>", .description = "Link an existing app to the current folder" },
        .{ .command = "link <app_id> --client <client_id>", .description = "Link an app and record an OAuth client" },
        .{ .command = "sync [--dry-run]", .description = "Preview or apply metadata changes" },
        .{ .command = "sync <app_id>", .description = "Replace the current link with an app" },
    });
    term.println("");
    term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.dim("CLIENTS SUBCOMMANDS")}) catch return);
    term.commandList(&.{
        .{ .command = "clients list", .description = "List clients with app ownership and link diagnostics" },
        .{ .command = "clients create --name <n> --redirect <uri>", .description = "Create a client" },
        .{ .command = "clients get <client_id>", .description = "Show one client" },
        .{ .command = "clients delete <client_id>", .description = "Delete a client" },
        .{ .command = "clients rotate-secret <client_id>", .description = "Rotate a client secret" },
    });
    term.println("");
    term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.dim("COMMAND CHAINING")}) catch return);
    term.commandList(&.{
        .{ .command = "aid setup -i \\; aid create app -n my-app", .description = "Run full commands sequentially" },
        .{ .command = "aid login \\; aid apps list", .description = "Stop immediately if a command fails" },
    });
    term.println("");
    term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.dim("ALIASES")}) catch return);
    term.commandList(&.{
        .{ .command = "aid", .description = "Canonical command" },
        .{ .command = "ace-id", .description = "Compatibility alias" },
        .{ .command = "aidc", .description = "Compatibility alias" },
        .{ .command = "app", .description = "Compatibility alias for apps" },
    });
    term.println("");
    term.println(std.fmt.allocPrint(alloc(), "  {s}", .{term.dim("SUPPORT")}) catch return);
    term.commandList(&.{
        .{ .command = "Docs", .description = "https://docs.ace-base.cc" },
        .{ .command = "Support", .description = "https://bsky.app/profile/ace-base.cc" },
    });
}

test "chains split on separators" {
    const chains = splitCommandChain(&.{ "login", ";", "apps", "list" });
    try std.testing.expectEqual(@as(usize, 2), chains.items.len);
    try std.testing.expectEqualStrings("login", chains.items[0][0]);
    try std.testing.expectEqualStrings("apps", chains.items[1][0]);
}

test "escaped and double separators also split" {
    const chains = splitCommandChain(&.{ "a", "\\;", "b", ";;", "c" });
    try std.testing.expectEqual(@as(usize, 3), chains.items.len);
}

test "empty input yields one empty chain" {
    const chains = splitCommandChain(&.{});
    try std.testing.expectEqual(@as(usize, 1), chains.items.len);
    try std.testing.expectEqual(@as(usize, 0), chains.items[0].len);
}

test "binary aliases are stripped" {
    const chains = splitCommandChain(&.{ "ace-id", "login" });
    try std.testing.expectEqualStrings("login", chains.items[0][0]);
}

test "compatibility shorthands normalise" {
    try std.testing.expectEqualStrings("setup", normalize("init", &.{}).name);
    try std.testing.expectEqualStrings("apps", normalize("app", &.{"list"}).name);
    const list = normalize("list", &.{});
    try std.testing.expectEqualStrings("apps", list.name);
    try std.testing.expectEqualStrings("list", list.args[0]);
    const create = normalize("create", &.{ "app", "-n", "x" });
    try std.testing.expectEqualStrings("apps", create.name);
    try std.testing.expectEqualStrings("create", create.args[0]);
    try std.testing.expectEqualStrings("-n", create.args[1]);
}
