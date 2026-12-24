//! doctor/checks_system.zig — environment, installation, configuration and
//! filesystem checks. Port of doctor/checks/system.rs (read-only).

const std = @import("std");
const builtin = @import("builtin");
const main_mod = @import("../main.zig");
const doctor = @import("mod.zig");
const context_mod = @import("context.zig");
const util = @import("../util.zig");
const config_mod = @import("../config/config.zig");
const project_config = @import("../config/project_config.zig");
const auth_token = @import("../auth_token.zig");
const dispatch = @import("../cli/dispatch.zig");

const alloc = main_mod.a;
const CheckResult = doctor.CheckResult;
const DoctorContext = context_mod.DoctorContext;

const CheckList = std.ArrayList(CheckResult);

fn osName() []const u8 {
    if (builtin.abi == .android) return "android";
    return switch (builtin.os.tag) {
        .linux => "linux",
        .macos => "macos",
        .windows => "windows",
        .freebsd => "freebsd",
        .netbsd => "netbsd",
        .openbsd => "openbsd",
        else => @tagName(builtin.os.tag),
    };
}

fn archName() []const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        .arm => "arm",
        else => @tagName(builtin.cpu.arch),
    };
}

/// Port of util::current_target_triple.
pub fn currentTargetTriple() ?[]const u8 {
    const os = osName();
    const arch = archName();
    const pairs = [_]struct { os: []const u8, arch: []const u8, triple: []const u8 }{
        .{ .os = "linux", .arch = "x86_64", .triple = "x86_64-unknown-linux-gnu" },
        .{ .os = "linux", .arch = "aarch64", .triple = "aarch64-unknown-linux-gnu" },
        .{ .os = "linux", .arch = "arm", .triple = "armv7-unknown-linux-gnueabihf" },
        .{ .os = "windows", .arch = "x86_64", .triple = "x86_64-pc-windows-msvc" },
        .{ .os = "windows", .arch = "aarch64", .triple = "aarch64-pc-windows-msvc" },
        .{ .os = "macos", .arch = "aarch64", .triple = "aarch64-apple-darwin" },
        .{ .os = "macos", .arch = "x86_64", .triple = "x86_64-apple-darwin" },
        .{ .os = "android", .arch = "aarch64", .triple = "aarch64-linux-android" },
        .{ .os = "android", .arch = "arm", .triple = "armv7-linux-androideabi" },
        .{ .os = "android", .arch = "x86_64", .triple = "x86_64-linux-android" },
    };
    for (pairs) |pair| {
        if (std.mem.eql(u8, pair.os, os) and std.mem.eql(u8, pair.arch, arch)) return pair.triple;
    }
    return null;
}

pub fn checkEnvironment(ctx: *const DoctorContext) CheckList {
    var results = CheckList.init(alloc());

    const os = osName();
    const arch = archName();
    const target = currentTargetTriple() orelse "custom";
    const stdout_tty = std.io.getStdOut().isTty();
    const stderr_tty = std.io.getStdErr().isTty();
    const stdin_tty = std.io.getStdIn().isTty();
    const ci = ctx.env("CI") != null;
    const no_color = ctx.env("NO_COLOR") != null;
    const term_env = ctx.env("TERM") orelse "(unset)";

    var platform = CheckResult.pass(
        "environment.platform",
        "environment",
        "Platform & terminal",
        std.fmt.allocPrint(alloc(), "{s}/{s} ({s})", .{ os, arch, target }) catch "platform",
    );
    platform.putEvidence("os", .{ .string = os });
    platform.putEvidence("arch", .{ .string = arch });
    platform.putEvidence("target", .{ .string = target });
    platform.putEvidence("stdin_tty", .{ .bool = stdin_tty });
    platform.putEvidence("stdout_tty", .{ .bool = stdout_tty });
    platform.putEvidence("stderr_tty", .{ .bool = stderr_tty });
    platform.putEvidence("ci", .{ .bool = ci });
    platform.putEvidence("no_color", .{ .bool = no_color });
    platform.putEvidence("term", .{ .string = term_env });
    results.append(platform) catch {};

    results.append(checkBrowser(ctx)) catch {};
    results.append(checkEnvVars(ctx)) catch {};
    return results;
}

fn checkBrowser(ctx: *const DoctorContext) CheckResult {
    if (ctx.env("BROWSER")) |raw| {
        const browser = std.mem.trim(u8, raw, " \t\r\n");
        if (browser.len != 0) {
            if (util.commandExists(browser)) {
                var check = CheckResult.pass(
                    "environment.browser",
                    "environment",
                    "Browser launcher",
                    std.fmt.allocPrint(alloc(), "Configured via BROWSER ({s}).", .{browser}) catch "BROWSER configured.",
                );
                check.putEvidence("source", .{ .string = "BROWSER" });
                check.putEvidence("command", .{ .string = browser });
                return check;
            }
            var check = CheckResult.warning(
                "environment.browser",
                "environment",
                "Browser launcher",
                std.fmt.allocPrint(alloc(), "BROWSER is set to `{s}`, which was not found on PATH.", .{browser}) catch "BROWSER not found on PATH.",
            );
            check.putEvidence("source", .{ .string = "BROWSER" });
            check.remediation = "Update or unset BROWSER, or open the authorize URL manually during `aid login`.";
            return check;
        }
    }

    const candidates: []const []const u8 = if (builtin.os.tag == .macos)
        &.{"open"}
    else if (builtin.os.tag == .windows)
        &.{"explorer.exe"}
    else
        &.{ "termux-open-url", "xdg-open" };

    for (candidates) |candidate| {
        if (util.commandExists(candidate)) {
            var check = CheckResult.pass(
                "environment.browser",
                "environment",
                "Browser launcher",
                std.fmt.allocPrint(alloc(), "Detected `{s}`.", .{candidate}) catch "Browser launcher detected.",
            );
            check.putEvidence("source", .{ .string = "default" });
            check.putEvidence("command", .{ .string = candidate });
            return check;
        }
    }

    var check = CheckResult.warning(
        "environment.browser",
        "environment",
        "Browser launcher",
        "No browser launcher found (headless environment).",
    );
    check.remediation = "Set BROWSER or copy the authorize URL printed by `aid login`.";
    return check;
}

fn redactDisplayValue(key: []const u8, value: []const u8) []const u8 {
    if (value.len == 0) return "(empty)";
    var upper_buf = alloc().alloc(u8, key.len) catch return "[REDACTED]";
    const upper = std.ascii.upperString(upper_buf[0..key.len], key);
    if (std.mem.indexOf(u8, upper, "SECRET") != null or
        std.mem.indexOf(u8, upper, "TOKEN") != null or
        std.mem.indexOf(u8, upper, "KEY") != null or
        std.mem.indexOf(u8, upper, "PASS") != null)
    {
        return "[REDACTED]";
    }
    if ((std.mem.endsWith(u8, upper, "_PROXY") and !std.mem.eql(u8, upper, "NO_PROXY")) or
        std.mem.startsWith(u8, value, "http://") or
        std.mem.startsWith(u8, value, "https://"))
    {
        return util.redactUrlCredentials(value) orelse "[INVALID URL]";
    }
    return value;
}

fn checkEnvVars(ctx: *const DoctorContext) CheckResult {
    var aidc_vars = std.json.ObjectMap.init(alloc());
    for (ctx.env_keys, ctx.env_values) |key, value| {
        const is_aidc = std.mem.startsWith(u8, key, "AIDC_");
        const is_proxy = std.mem.eql(u8, key, "HTTPS_PROXY") or std.mem.eql(u8, key, "https_proxy") or
            std.mem.eql(u8, key, "HTTP_PROXY") or std.mem.eql(u8, key, "http_proxy") or
            std.mem.eql(u8, key, "NO_PROXY") or std.mem.eql(u8, key, "no_proxy");
        if (!is_aidc and !is_proxy) continue;
        aidc_vars.put(key, .{ .string = redactDisplayValue(key, value) }) catch {};
    }

    const count = aidc_vars.count();
    const msg = if (count == 0)
        "No AIDC_* or proxy environment overrides are set."
    else
        std.fmt.allocPrint(alloc(), "{d} AIDC_*/proxy environment variable(s) present (values redacted where sensitive).", .{count}) catch "AIDC_*/proxy overrides present.";

    var check = CheckResult.pass("environment.env_vars", "environment", "Environment variables", msg);
    check.putEvidence("count", .{ .integer = @intCast(count) });
    if (count > 0) {
        check.putEvidence("variables", .{ .object = aidc_vars });
    }
    return check;
}

pub fn checkInstallation(ctx: *const DoctorContext) CheckList {
    _ = ctx;
    var results = CheckList.init(alloc());

    const version = dispatch.VERSION;
    const exe = util.currentExe();
    const source = util.detectInstallSource(exe);

    var binary_check = if (exe) |path|
        CheckResult.pass(
            "installation.binary",
            "installation",
            "CLI binary",
            std.fmt.allocPrint(alloc(), "aid {s} ({s}) at {s}", .{ version, source, path }) catch "CLI binary found.",
        )
    else
        CheckResult.warning(
            "installation.binary",
            "installation",
            "CLI binary",
            std.fmt.allocPrint(alloc(), "aid {s} (could not resolve executable path).", .{version}) catch "Could not resolve executable path.",
        );
    if (exe) |path| binary_check.putEvidence("path", .{ .string = path });
    binary_check.putEvidence("version", .{ .string = version });
    binary_check.putEvidence("install_source", .{ .string = source });
    if (currentTargetTriple()) |triple| {
        binary_check.putEvidence("target", .{ .string = triple });
    }
    results.append(binary_check) catch {};

    const on_path = util.findCommands("aid");
    if (on_path.len == 0) {
        var check = CheckResult.warning(
            "installation.path",
            "installation",
            "PATH discovery",
            "`aid` was not found on PATH.",
        );
        check.remediation = "Add the directory containing `aid` to your PATH.";
        results.append(check) catch {};
    } else if (on_path.len > 1) {
        const joined = std.mem.join(alloc(), ", ", on_path) catch "";
        var check = CheckResult.warning(
            "installation.path",
            "installation",
            "PATH discovery",
            std.fmt.allocPrint(alloc(), "Multiple `aid` executables found on PATH ({d}).", .{on_path.len}) catch "Multiple `aid` executables on PATH.",
        );
        check.putEvidence("matches", .{ .string = joined });
        check.remediation = "Remove older copies (such as legacy `ace-id-cli`) to avoid version shadowing.";
        results.append(check) catch {};
    } else {
        var check = CheckResult.pass(
            "installation.path",
            "installation",
            "PATH discovery",
            std.fmt.allocPrint(alloc(), "Resolved on PATH: {s}", .{on_path[0]}) catch "Resolved on PATH.",
        );
        check.putEvidence("path", .{ .string = on_path[0] });
        results.append(check) catch {};
    }

    const legacy_bins = util.findCommands("ace-id-cli");
    if (legacy_bins.len > 0) {
        const joined = std.mem.join(alloc(), ", ", legacy_bins) catch "";
        var check = CheckResult.warning(
            "installation.legacy_cli",
            "installation",
            "Legacy CLI package",
            std.fmt.allocPrint(alloc(), "Found legacy `ace-id-cli` binary on PATH ({s}).", .{joined}) catch "Found legacy `ace-id-cli` binary on PATH.",
        );
        check.putEvidence("matches", .{ .string = joined });
        check.remediation = "Run `aid migrate` and uninstall the legacy `ace-id-cli` package.";
        results.append(check) catch {};
    }

    return results;
}

pub fn checkConfiguration(ctx: *const DoctorContext) CheckList {
    var results = CheckList.init(alloc());

    if (ctx.config) |config| {
        var runtime = CheckResult.pass(
            "configuration.runtime",
            "configuration",
            "Runtime configuration",
            std.fmt.allocPrint(alloc(), "Issuer {s} (client {s}).", .{ config.issuer, config.client_id }) catch "Runtime configuration parsed.",
        );
        runtime.putEvidence("issuer", .{ .string = config.issuer });
        runtime.putEvidence("client_id", .{ .string = config.client_id });
        runtime.putEvidence("callback_port", .{ .integer = config.callback_port });
        runtime.putEvidence("scopes", .{ .string = config.scopes });
        runtime.putEvidence("request_timeout_ms", .{ .integer = config.request_timeout_ms });
        runtime.putEvidence("callback_timeout_ms", .{ .integer = config.callback_timeout_ms });
        runtime.putEvidence("refresh_leeway_ms", .{ .integer = config.refresh_leeway_ms });
        results.append(runtime) catch {};

        results.append(checkCallbackPort(config)) catch {};
    } else {
        var runtime = CheckResult.fail(
            "configuration.runtime",
            "configuration",
            "Runtime configuration",
            ctx.config_err orelse "invalid configuration",
        );
        runtime.remediation = "Fix or unset the invalid AIDC_* environment variable.";
        results.append(runtime) catch {};
        results.append(CheckResult.skipped(
            "configuration.callback_port",
            "configuration",
            "OAuth callback port",
            "Skipped because runtime configuration is invalid.",
        )) catch {};
    }

    results.append(checkOverrides(ctx)) catch {};
    results.append(checkProxy(ctx)) catch {};
    return results;
}

fn checkCallbackPort(config: config_mod.Config) CheckResult {
    const addr = std.net.Address.parseIp4("127.0.0.1", @intCast(config.callback_port)) catch {
        var check = CheckResult.warning(
            "configuration.callback_port",
            "configuration",
            "OAuth callback port",
            std.fmt.allocPrint(alloc(), "Could not probe 127.0.0.1:{d}: invalid address.", .{config.callback_port}) catch "Could not probe callback port.",
        );
        check.putEvidence("port", .{ .integer = config.callback_port });
        return check;
    };
    const fd = std.posix.socket(addr.any.family, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0) catch {
        var check = CheckResult.warning(
            "configuration.callback_port",
            "configuration",
            "OAuth callback port",
            std.fmt.allocPrint(alloc(), "Could not probe 127.0.0.1:{d}: {s}.", .{ config.callback_port, "socket unavailable" }) catch "Could not probe callback port.",
        );
        check.putEvidence("port", .{ .integer = config.callback_port });
        return check;
    };
    defer std.posix.close(fd);
    std.posix.bind(fd, &addr.any, addr.getOsSockLen()) catch |e| {
        var check = if (e == error.AddressInUse)
            CheckResult.warning(
                "configuration.callback_port",
                "configuration",
                "OAuth callback port",
                std.fmt.allocPrint(alloc(), "127.0.0.1:{d} is currently in use.", .{config.callback_port}) catch "Callback port in use.",
            )
        else
            CheckResult.warning(
                "configuration.callback_port",
                "configuration",
                "OAuth callback port",
                std.fmt.allocPrint(alloc(), "Could not probe 127.0.0.1:{d}: {s}.", .{ config.callback_port, @errorName(e) }) catch "Could not probe callback port.",
            );
        if (e == error.AddressInUse) {
            check.remediation = "Close the process listening on that port or set AIDC_PORT before running `aid login`.";
        }
        check.putEvidence("port", .{ .integer = config.callback_port });
        return check;
    };
    var check = CheckResult.pass(
        "configuration.callback_port",
        "configuration",
        "OAuth callback port",
        std.fmt.allocPrint(alloc(), "127.0.0.1:{d} is available.", .{config.callback_port}) catch "Callback port available.",
    );
    check.putEvidence("port", .{ .integer = config.callback_port });
    return check;
}

fn checkOverrides(ctx: *const DoctorContext) CheckResult {
    var issues = std.ArrayList([]const u8).init(alloc());
    var evidence = std.json.ObjectMap.init(alloc());

    const url_keys = [_][]const u8{ config_mod.SDK_RELEASE_BASE_ENV, config_mod.UPDATE_URL_ENV };
    for (url_keys) |key| {
        if (ctx.env(key)) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) continue;
            const redacted = util.redactUrlCredentials(trimmed) orelse "[INVALID URL]";
            evidence.put(key, .{ .string = redacted }) catch {};
            if (!config_mod.isPermittedDownloadUrl(trimmed)) {
                issues.append(std.fmt.allocPrint(alloc(), "{s} is not a permitted HTTPS or http://127.0.0.1 URL (credentials forbidden) and will be ignored.", .{key}) catch "") catch {};
            }
        }
    }

    if (ctx.env(config_mod.SDK_INSTALL_TIMEOUT_ENV)) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len != 0) {
            evidence.put(config_mod.SDK_INSTALL_TIMEOUT_ENV, .{ .string = trimmed }) catch {};
            const parsed = std.fmt.parseInt(u64, trimmed, 10) catch 0;
            if (parsed == 0) {
                issues.append(std.fmt.allocPrint(alloc(), "{s} must be a positive integer (milliseconds); default 300000ms will be used.", .{config_mod.SDK_INSTALL_TIMEOUT_ENV}) catch "") catch {};
            }
        }
    }

    var check = if (issues.items.len == 0)
        CheckResult.pass(
            "configuration.overrides",
            "configuration",
            "Optional URL & timeout overrides",
            if (evidence.count() == 0)
                "Using default endpoints and SDK install timeout."
            else
                "All optional overrides are valid.",
        )
    else
        CheckResult.warning(
            "configuration.overrides",
            "configuration",
            "Optional URL & timeout overrides",
            std.mem.join(alloc(), " ", issues.items) catch "",
        );
    if (issues.items.len > 0) {
        check.remediation = "Update or unset the reported environment variables.";
    }
    check.evidence = evidence;
    return check;
}

fn checkProxy(ctx: *const DoctorContext) CheckResult {
    var evidence = std.json.ObjectMap.init(alloc());
    var invalid = std.ArrayList([]const u8).init(alloc());

    const proxy_keys = [_][]const u8{ "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy" };
    for (proxy_keys) |key| {
        if (ctx.env(key)) |raw| {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) continue;
            if (util.redactUrlCredentials(trimmed)) |redacted| {
                if (proxyUrlParses(trimmed)) {
                    evidence.put(key, .{ .string = redacted }) catch {};
                    continue;
                }
            }
            evidence.put(key, .{ .string = "[INVALID URL]" }) catch {};
            invalid.append(key) catch {};
        }
    }

    const no_proxy_keys = [_][]const u8{ "NO_PROXY", "no_proxy" };
    for (no_proxy_keys) |key| {
        if (ctx.env(key)) |raw| {
            evidence.put(key, .{ .string = if (raw.len == 0) "(empty)" else raw }) catch {};
        }
    }

    var check = if (invalid.items.len > 0)
        CheckResult.fail(
            "configuration.proxy",
            "configuration",
            "HTTP proxy settings",
            std.fmt.allocPrint(alloc(), "Invalid proxy URL in: {s}.", .{std.mem.join(alloc(), ", ", invalid.items) catch ""}) catch "Invalid proxy URL.",
        )
    else if (evidence.count() == 0)
        CheckResult.pass(
            "configuration.proxy",
            "configuration",
            "HTTP proxy settings",
            "No proxy configured (direct connections).",
        )
    else
        CheckResult.pass(
            "configuration.proxy",
            "configuration",
            "HTTP proxy settings",
            "Proxy configuration parsed cleanly.",
        );
    if (invalid.items.len > 0) {
        check.remediation = "Set a valid proxy URL (e.g. http://proxy.example:8080) or unset the variable.";
    }
    check.evidence = evidence;
    return check;
}

/// Rust uses ureq::Proxy::new(raw).is_ok(); approximate with scheme://host
/// URL parsing (any absolute URL with scheme and host parses in ureq).
fn proxyUrlParses(raw: []const u8) bool {
    return config_mod.parseUrl(raw) != null;
}

pub fn checkFilesystem(ctx: *const DoctorContext) CheckList {
    var results = CheckList.init(alloc());

    if (ctx.config_dir) |dir| {
        results.append(checkConfigDir(dir)) catch {};
        results.append(checkTempFiles(dir)) catch {};
    } else {
        var check = CheckResult.fail(
            "filesystem.config_dir",
            "filesystem",
            "Configuration directory",
            ctx.config_dir_err orelse "configuration directory unavailable",
        );
        check.remediation = "Set XDG_CONFIG_HOME (or HOME / APPDATA on Windows).";
        results.append(check) catch {};
        results.append(CheckResult.skipped(
            "filesystem.temp_files",
            "filesystem",
            "Temporary files",
            "Skipped because configuration directory is unavailable.",
        )) catch {};
    }

    results.append(checkProjectConfigPerms(std.fmt.allocPrint(alloc(), "{s}/{s}", .{ ctx.cwd, project_config.CONFIG_FILE }) catch project_config.CONFIG_FILE)) catch {};

    const tmp = tempDir();
    const tmp_check = if (isDir(tmp)) blk: {
        var c = CheckResult.pass(
            "filesystem.temp_dir",
            "filesystem",
            "System temporary directory",
            std.fmt.allocPrint(alloc(), "Accessible at {s}.", .{tmp}) catch "Temporary directory accessible.",
        );
        // Rust parity: only the pass branch carries evidence.
        c.putEvidence("path", .{ .string = tmp });
        break :blk c;
    } else CheckResult.warning(
        "filesystem.temp_dir",
        "filesystem",
        "System temporary directory",
        std.fmt.allocPrint(alloc(), "Temporary directory {s} is not available.", .{tmp}) catch "Temporary directory not available.",
    );
    results.append(tmp_check) catch {};

    return results;
}

/// Rust std::env::temp_dir(): TMPDIR, else /tmp.
fn tempDir() []const u8 {
    if (std.process.getEnvVarOwned(alloc(), "TMPDIR")) |v| {
        if (v.len > 0) return v;
    } else |_| {}
    return "/tmp";
}

fn isDir(path: []const u8) bool {
    const info = auth_token.statNoFollow(path) orelse return false;
    return info.is_dir and !info.is_symlink;
}

fn octal(mode: u32) []const u8 {
    return std.fmt.allocPrint(alloc(), "{o:0>4}", .{mode}) catch "0000";
}

fn checkConfigDir(dir: []const u8) CheckResult {
    const info = auth_token.statNoFollow(dir) orelse {
        // Distinguish NotFound (pass) from other failures.
        _ = std.fs.cwd().access(dir, .{}) catch {
            var check = CheckResult.pass(
                "filesystem.config_dir",
                "filesystem",
                "Configuration directory",
                std.fmt.allocPrint(alloc(), "{s} does not exist yet (will be created on sign-in).", .{dir}) catch "Configuration directory does not exist yet.",
            );
            check.putEvidence("path", .{ .string = dir });
            check.putEvidence("exists", .{ .bool = false });
            return check;
        };
        return CheckResult.fail(
            "filesystem.config_dir",
            "filesystem",
            "Configuration directory",
            std.fmt.allocPrint(alloc(), "Could not inspect {s}.", .{dir}) catch "Could not inspect configuration directory.",
        );
    };
    if (info.is_symlink or !info.is_dir) {
        var check = CheckResult.fail(
            "filesystem.config_dir",
            "filesystem",
            "Configuration directory",
            std.fmt.allocPrint(alloc(), "{s} is a symlink or not a directory.", .{dir}) catch "Configuration directory is a symlink or not a directory.",
        );
        check.putEvidence("path", .{ .string = dir });
        check.remediation = "Replace it with a private directory owned by your user (mode 0700).";
        return check;
    }
    if (info.mode & 0o077 != 0) {
        var check = CheckResult.warning(
            "filesystem.config_dir",
            "filesystem",
            "Configuration directory",
            std.fmt.allocPrint(alloc(), "{s} has mode {s}; expected 0700.", .{ dir, octal(info.mode) }) catch "Configuration directory has loose permissions.",
        );
        check.putEvidence("path", .{ .string = dir });
        check.putEvidence("mode", .{ .string = octal(info.mode) });
        check.putEvidence("expected_mode", .{ .string = "0700" });
        check.remediation = "Run `aid doctor --fix` or `chmod 0700` on the directory.";
        check.putRepair("filesystem.fix_config_dir_permissions");
        return check;
    }
    var check = CheckResult.pass(
        "filesystem.config_dir",
        "filesystem",
        "Configuration directory",
        std.fmt.allocPrint(alloc(), "{s} (mode {s}).", .{ dir, octal(info.mode) }) catch "Configuration directory permissions OK.",
    );
    check.putEvidence("path", .{ .string = dir });
    check.putEvidence("mode", .{ .string = octal(info.mode) });
    return check;
}

fn checkTempFiles(dir: []const u8) CheckResult {
    const info = auth_token.statNoFollow(dir) orelse {
        return CheckResult.pass(
            "filesystem.temp_files",
            "filesystem",
            "Temporary files",
            "No leftover temporary files.",
        );
    };
    if (info.is_symlink or !info.is_dir) {
        return CheckResult.skipped(
            "filesystem.temp_files",
            "filesystem",
            "Temporary files",
            "Skipped because configuration directory is not a regular directory.",
        );
    }
    var dir_handle = std.fs.cwd().openDir(dir, .{ .iterate = true }) catch {
        return CheckResult.warning(
            "filesystem.temp_files",
            "filesystem",
            "Temporary files",
            "Could not list configuration directory.",
        );
    };
    defer dir_handle.close();
    var temps = std.ArrayList([]const u8).init(alloc());
    var it = dir_handle.iterate();
    while (it.next() catch null) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".tmp")) continue;
        const full = std.fmt.allocPrint(alloc(), "{s}/{s}", .{ dir, entry.name }) catch continue;
        const fi = auth_token.statNoFollow(full) orelse continue;
        if (fi.is_symlink or !fi.is_file) continue;
        temps.append(entry.name) catch {};
    }
    if (temps.items.len == 0) {
        return CheckResult.pass(
            "filesystem.temp_files",
            "filesystem",
            "Temporary files",
            "No leftover temporary files.",
        );
    }
    std.mem.sort([]const u8, temps.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    var check = CheckResult.warning(
        "filesystem.temp_files",
        "filesystem",
        "Temporary files",
        std.fmt.allocPrint(alloc(), "{d} leftover *.tmp file(s) in configuration directory.", .{temps.items.len}) catch "Leftover temporary files found.",
    );
    check.putEvidence("count", .{ .integer = @intCast(temps.items.len) });
    check.putEvidence("files", .{ .string = std.mem.join(alloc(), ", ", temps.items) catch "" });
    check.remediation = "Run `aid doctor --fix` or `aid cache clean --all`.";
    check.putRepair("filesystem.clean_stale_temp_files");
    return check;
}

fn checkProjectConfigPerms(path: []const u8) CheckResult {
    const info = auth_token.statNoFollow(path) orelse {
        _ = std.fs.cwd().access(path, .{}) catch {
            return CheckResult.skipped(
                "filesystem.project_config_permissions",
                "filesystem",
                "Project config permissions",
                "No .aid.json in the current directory.",
            );
        };
        return CheckResult.fail(
            "filesystem.project_config_permissions",
            "filesystem",
            "Project config permissions",
            std.fmt.allocPrint(alloc(), "Could not inspect {s}.", .{project_config.CONFIG_FILE}) catch "Could not inspect .aid.json.",
        );
    };
    if (info.is_symlink or !info.is_file) {
        var check = CheckResult.fail(
            "filesystem.project_config_permissions",
            "filesystem",
            "Project config permissions",
            std.fmt.allocPrint(alloc(), "{s} is a symlink or not a regular file.", .{project_config.CONFIG_FILE}) catch ".aid.json is a symlink or not a regular file.",
        );
        check.remediation = "Replace .aid.json with a regular file.";
        return check;
    }
    if (info.mode & 0o077 != 0) {
        var check = CheckResult.warning(
            "filesystem.project_config_permissions",
            "filesystem",
            "Project config permissions",
            std.fmt.allocPrint(alloc(), "{s} has mode {s}; expected 0600.", .{ project_config.CONFIG_FILE, octal(info.mode) }) catch ".aid.json has loose permissions.",
        );
        check.putEvidence("mode", .{ .string = octal(info.mode) });
        check.putEvidence("expected_mode", .{ .string = "0600" });
        check.remediation = "Run `aid doctor --fix` or `chmod 0600 .aid.json`.";
        check.putRepair("filesystem.fix_project_config_permissions");
        return check;
    }
    var check = CheckResult.pass(
        "filesystem.project_config_permissions",
        "filesystem",
        "Project config permissions",
        std.fmt.allocPrint(alloc(), "{s} (mode {s}).", .{ project_config.CONFIG_FILE, octal(info.mode) }) catch ".aid.json permissions OK.",
    );
    check.putEvidence("mode", .{ .string = octal(info.mode) });
    return check;
}
