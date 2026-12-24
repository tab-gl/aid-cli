//! spinner.zig — lightweight progress spinner. Port of
//! rust/crates/aid-core/src/terminal/spinner.rs (Spinner struct only; the
//! ProgressBar lives with the SDK install command later).
//!
//! All live animation writes go to `stderr` and are disabled when `stderr` is
//! not a terminal, or when NO_COLOR/TERM=dumb, --quiet, --json, or
//! --screen-reader is active.

const std = @import("std");
const main_mod = @import("main.zig");
const term = @import("term.zig");

const alloc = main_mod.a;

const UNICODE_FRAMES = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
const ASCII_FRAMES = [_][]const u8{ "-", "\\", "|", "/" };
const INTERVAL_MS: u64 = 100;

fn liveStderrEnabled() bool {
    return !term.envDisablesColor() and !term.isQuiet() and !term.isJsonMode() and
        !term.isScreenReader() and term.stderrIsTty();
}

pub const Spinner = struct {
    message: []const u8,
    stop: std.atomic.Value(bool),
    thread: ?std.Thread = null,
    enabled: bool,
    ascii: bool,
    start_ms: i64 = 0,

    /// Start a spinner; no-op (plus a WORKING line for screen readers) when
    /// live output is disabled. Heap-allocated so the render thread owns a
    /// stable pointer (the CLI arena frees it at exit).
    pub fn start(message: []const u8) *Spinner {
        const enabled = liveStderrEnabled();
        const ascii = term.useAscii();
        if (!enabled and term.isScreenReader() and !term.isQuiet() and !term.isJsonMode()) {
            term.eprintln(std.fmt.allocPrint(alloc(), "WORKING: {s}", .{message}) catch message);
        }
        const self = alloc().create(Spinner) catch {
            // Degraded fallback: static sentinel that never spawns a thread.
            return &FALLBACK;
        };
        self.* = Spinner{
            .message = message,
            .stop = std.atomic.Value(bool).init(false),
            .thread = null,
            .enabled = enabled,
            .ascii = ascii,
            .start_ms = std.time.milliTimestamp(),
        };
        if (enabled) {
            self.thread = std.Thread.spawn(.{}, renderLoop, .{self}) catch null;
        }
        return self;
    }

    fn renderLoop(self: *Spinner) void {
        const frames: []const []const u8 = if (self.ascii) &ASCII_FRAMES else &UNICODE_FRAMES;
        var index: usize = 0;
        var stderr_buffer: [512]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            // Elapsed seconds in the live frame (TTY-only by construction).
            const elapsed: f64 = @as(f64, @floatFromInt(std.time.milliTimestamp() -| self.start_ms)) / 1000.0;
            const line = std.fmt.bufPrint(&stderr_buffer, "\r  {s} {s} ({d:.1}s)", .{ frames[index % frames.len], self.message, elapsed }) catch return;
            std.io.getStdErr().writeAll(line) catch return;
            index += 1;
            std.time.sleep(INTERVAL_MS * std.time.ns_per_ms);
        }
    }

    /// Finish the spinner and print a success line (same shape as `success`).
    pub fn succeed(self: *Spinner, message: []const u8) void {
        self.finish();
        term.success(message);
    }

    /// Finish the spinner without printing; the caller reports the error once.
    pub fn fail(self: *Spinner) void {
        self.finish();
    }

    fn finish(self: *Spinner) void {
        self.stop.store(true, .release);
        if (self.thread) |handle| {
            handle.join();
            self.thread = null;
        }
        if (self.enabled) {
            std.io.getStdErr().writeAll("\r\x1b[2K") catch {};
        }
    }
};

var FALLBACK = Spinner{ .message = "", .stop = std.atomic.Value(bool).init(true), .enabled = false, .ascii = true };

test "spinner is a no-op without a terminal" {
    const spinner = Spinner.start("working");
    try std.testing.expect(!spinner.enabled);
    spinner.fail();
}
