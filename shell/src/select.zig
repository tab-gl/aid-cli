//! select.zig — interactive selection list (arrow keys, type-to-filter) with
//! numbered and screen-reader fallbacks. Port of aid-core terminal/prompts.rs
//! `select`; lives in the shell because core does no terminal I/O.
//!
//! Behaviour parity:
//! * non-interactive  -> error "Interactive selection requires a terminal
//!   (or remove --no-interactive)."
//! * screen-reader or no raw mode -> numbered fallback (always safe)
//! * raw mode: ↑/↓ move, type-to-filter when `searchable`, j/k and q only
//!   when NOT searchable, Enter selects, Esc/Ctrl-C cancels (returns null),
//!   12-item sliding window, `(no matching entries)` empty state.

const std = @import("std");
const main_mod = @import("main.zig");
const term = @import("term.zig");
const errmod = @import("err.zig");

const alloc = main_mod.a;

pub const SelectOption = struct {
    label: []const u8,
    description: ?[]const u8 = null,

    pub fn new(label: []const u8, description: ?[]const u8) SelectOption {
        return .{ .label = label, .description = description };
    }
};

pub const Key = union(enum) {
    up,
    down,
    enter,
    esc,
    backspace,
    ctrl_c,
    char: u8,
    other,
};

const MAX_VISIBLE: usize = 12;

/// Present a selection list. Returns null when cancelled (Esc / q).
pub fn select(title: []const u8, options: []const SelectOption, default_index: usize, searchable: bool) error{AidFailure}!?usize {
    if (options.len == 0) return null;
    if (!term.isInteractive()) {
        errmod.last_error = errmod.withKind(.cancelled, "Interactive selection requires a terminal (or remove --no-interactive).");
        return error.AidFailure;
    }
    const start = @min(default_index, options.len - 1);
    if (!term.isScreenReader()) {
        if (RawModeGuard.enter()) |guard| {
            defer guard.dropGuard();
            return selectRaw(title, options, start, searchable);
        }
    }
    return selectNumbered(title, options, start);
}

fn selectNumbered(title: []const u8, options: []const SelectOption, default_index: usize) error{AidFailure}!?usize {
    term.println("");
    term.println(std.fmt.allocPrint(alloc(), "  {s}", .{title}) catch title);
    for (options, 0..) |opt, idx| {
        const marker = if (idx == default_index) " (default)" else "";
        if (opt.description) |desc| {
            term.println(std.fmt.allocPrint(alloc(), "  {d}) {s} - {s}{s}", .{ idx + 1, opt.label, desc, marker }) catch opt.label);
        } else {
            term.println(std.fmt.allocPrint(alloc(), "  {d}) {s}{s}", .{ idx + 1, opt.label, marker }) catch opt.label);
        }
    }
    const stdin = std.io.getStdIn().reader();
    while (true) {
        term.writeOutRaw(std.fmt.allocPrint(alloc(), "  Choose [1-{d}] or q to cancel (default {d}): ", .{ options.len, default_index + 1 }) catch "  Choose: ");
        term.flushAll();
        var line_buf: [256]u8 = undefined;
        const raw = stdin.readUntilDelimiterOrEof(&line_buf, '\n') catch "" orelse "";
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return default_index;
        const lowered = std.ascii.allocLowerString(alloc(), trimmed) catch trimmed;
        if (std.mem.eql(u8, lowered, "q") or std.mem.eql(u8, lowered, "quit") or std.mem.eql(u8, lowered, "cancel")) {
            return null;
        }
        const num = std.fmt.parseInt(usize, trimmed, 10) catch {
            term.println(std.fmt.allocPrint(alloc(), "  Please enter a number between 1 and {d}.", .{options.len}) catch "");
            continue;
        };
        if (num >= 1 and num <= options.len) return num - 1;
        term.println(std.fmt.allocPrint(alloc(), "  Please enter a number between 1 and {d}.", .{options.len}) catch "");
    }
}

pub fn filterIndices(options: []const SelectOption, query: []const u8, out: *std.ArrayList(usize)) void {
    const q = std.mem.trim(u8, query, " \t");
    for (options, 0..) |opt, idx| {
        if (q.len == 0) {
            out.append(idx) catch {};
            continue;
        }
        const lower = std.ascii.allocLowerString(alloc(), q) catch q;
        const label_lower = std.ascii.allocLowerString(alloc(), opt.label) catch opt.label;
        if (std.mem.indexOf(u8, label_lower, lower) != null) {
            out.append(idx) catch {};
            continue;
        }
        if (opt.description) |d| {
            const desc_lower = std.ascii.allocLowerString(alloc(), d) catch d;
            if (std.mem.indexOf(u8, desc_lower, lower) != null) {
                out.append(idx) catch {};
            }
        }
    }
}

fn writeSelected(out: *std.ArrayList(u8), options: []const SelectOption, idx: usize, pointer: []const u8) void {
    const opt = options[idx];
    if (std.mem.eql(u8, pointer, ">")) {
        out.appendSlice("  > ") catch {};
        out.appendSlice(term.bold(opt.label)) catch {};
    } else {
        out.appendSlice("  ") catch {};
        out.appendSlice(pointer) catch {};
        out.appendSlice(" ") catch {};
        out.appendSlice(term.bold(opt.label)) catch {};
    }
    if (opt.description) |desc| {
        out.appendSlice("  ") catch {};
        out.appendSlice(term.dim(desc)) catch {};
    }
    out.append('\n') catch {};
}

fn selectRaw(title: []const u8, options: []const SelectOption, default_index: usize, searchable: bool) error{AidFailure}!?usize {
    var query = std.ArrayList(u8).init(alloc());
    var cursor = default_index;
    var drawn_lines: usize = 0;
    const pointer = term.glyph("❯", ">");
    const stdin = std.io.getStdIn();

    while (true) {
        var filtered = std.ArrayList(usize).init(alloc());
        filterIndices(options, query.items, &filtered);
        if (filtered.items.len == 0) {
            cursor = 0;
        } else if (cursor >= filtered.items.len) {
            cursor = filtered.items.len - 1;
        }

        var out = std.ArrayList(u8).init(alloc());
        if (drawn_lines > 0) {
            out.appendSlice(std.fmt.allocPrint(alloc(), "\r\x1b[{d}A\x1b[J", .{drawn_lines}) catch "") catch {};
        }
        var lines: usize = 0;
        const help = if (searchable)
            "↑/↓ move, type to filter, Enter select, Esc cancel"
        else
            "↑/↓ move, Enter select, Esc cancel";
        out.appendSlice(std.fmt.allocPrint(alloc(), "  {s}  {s}\n", .{ term.bold(title), term.dim(std.fmt.allocPrint(alloc(), "({s})", .{help}) catch "") }) catch "") catch {};
        lines += 1;
        if (searchable) {
            out.appendSlice(std.fmt.allocPrint(alloc(), "  {s} {s}\n", .{ term.dim("Filter:"), query.items }) catch "") catch {};
            lines += 1;
        }
        if (filtered.items.len == 0) {
            out.appendSlice(std.fmt.allocPrint(alloc(), "    {s}\n", .{term.dim("(no matching entries)")}) catch "") catch {};
            lines += 1;
        } else {
            const window_start = cursor -| (MAX_VISIBLE / 2);
            const window_end = @min(window_start + MAX_VISIBLE, filtered.items.len);
            for (filtered.items[window_start..window_end], 0..) |orig_idx, pos| {
                const actual = window_start + pos;
                if (actual == cursor) {
                    writeSelected(&out, options, orig_idx, pointer);
                } else {
                    const opt = options[orig_idx];
                    out.appendSlice("    ") catch {};
                    out.appendSlice(opt.label) catch {};
                    if (opt.description) |desc| {
                        out.appendSlice("  ") catch {};
                        out.appendSlice(term.dim(desc)) catch {};
                    }
                    out.append('\n') catch {};
                }
                lines += 1;
            }
        }
        term.writeOutRaw(out.items);
        term.flushAll();
        drawn_lines = lines;

        const key = readKey(stdin) catch .esc;
        switch (key) {
            .up => {
                if (filtered.items.len != 0) {
                    cursor = if (cursor == 0) filtered.items.len - 1 else cursor - 1;
                }
            },
            .down => {
                if (filtered.items.len != 0) {
                    cursor = (cursor + 1) % filtered.items.len;
                }
            },
            .char => |ch| {
                if (!searchable and ch == 'k') {
                    if (filtered.items.len != 0) {
                        cursor = if (cursor == 0) filtered.items.len - 1 else cursor - 1;
                    }
                } else if (!searchable and ch == 'j') {
                    if (filtered.items.len != 0) {
                        cursor = (cursor + 1) % filtered.items.len;
                    }
                } else if (!searchable and ch == 'q') {
                    return null;
                } else if (searchable and ch >= 0x20 and ch < 0x7f) {
                    query.append(ch) catch {};
                    cursor = 0;
                }
            },
            .enter => {
                if (cursor < filtered.items.len) {
                    return filtered.items[cursor];
                }
            },
            .backspace => {
                if (searchable and query.items.len > 0) {
                    _ = query.pop();
                    cursor = 0;
                }
            },
            .esc, .ctrl_c => return null,
            .other => {},
        }
    }
}

fn readKey(stdin: std.fs.File) !Key {
    var buf: [1]u8 = undefined;
    const n = stdin.read(&buf) catch return .esc;
    if (n == 0) return .esc;
    switch (buf[0]) {
        3 => return .ctrl_c,
        '\r', '\n' => return .enter,
        8, 127 => return .backspace,
        27 => {
            if (stdinHasPendingByte(40)) {
                var seq: [1]u8 = undefined;
                const n1 = stdin.read(&seq) catch return .esc;
                if (n1 == 1 and (seq[0] == '[' or seq[0] == 'O') and stdinHasPendingByte(40)) {
                    const n2 = stdin.read(&seq) catch return .esc;
                    if (n2 == 1) {
                        return switch (seq[0]) {
                            'A' => .up,
                            'B' => .down,
                            else => .other,
                        };
                    }
                }
            }
            return .esc;
        },
        else => |byte| {
            if (byte < 0x80) return .{ .char = byte };
            return .other;
        },
    }
}

fn stdinHasPendingByte(timeout_ms: i32) bool {
    var pfd = [_]std.posix.pollfd{.{
        .fd = std.io.getStdIn().handle,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    const ready = std.posix.poll(&pfd, @intCast(@max(timeout_ms, 0))) catch return false;
    return ready > 0 and (pfd[0].revents & std.posix.POLL.IN) != 0;
}

const RawModeGuard = struct {
    original: std.posix.termios,

    fn enter() ?RawModeGuard {
        const fd = std.io.getStdIn().handle;
        const original = std.posix.tcgetattr(fd) catch return null;
        var raw = original;
        // ICANON | ECHO off, VMIN=1, VTIME=0 (Rust parity).
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.cc[@intFromEnum(std.posix.VMIN)] = 1;
        raw.cc[@intFromEnum(std.posix.VTIME)] = 0;
        std.posix.tcsetattr(fd, std.posix.TCSANOW, raw) catch return null;
        return RawModeGuard{ .original = original };
    }

    fn dropGuard(self: RawModeGuard) void {
        const fd = std.io.getStdIn().handle;
        std.posix.tcsetattr(fd, std.posix.TCSANOW, self.original) catch {};
    }
};

test "filter matches labels and descriptions" {
    const opts = [_]SelectOption{
        SelectOption.new("doctor", "Check CLI health"),
        SelectOption.new("login", "Authenticate"),
    };
    var out = std.ArrayList(usize).init(std.testing.allocator);
    defer out.deinit();
    filterIndices(&opts, "", &out);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, out.items);
    out.clearRetainingCapacity();
    filterIndices(&opts, "health", &out);
    try std.testing.expectEqualSlices(usize, &.{0}, out.items);
    out.clearRetainingCapacity();
    filterIndices(&opts, "LOG", &out);
    try std.testing.expectEqualSlices(usize, &.{1}, out.items);
    out.clearRetainingCapacity();
    filterIndices(&opts, "zzz", &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}
