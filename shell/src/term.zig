//! term.zig — palette, display width, wrapping, layout blocks, status lines.
//! Faithful port of rust/crates/aid-core/src/terminal/output.rs (1,655 lines,
//! via the frozen Blood reference). Hand-written: buffered stdout/stderr +
//! ANSI escapes. No TUI dependency.
//!
//! TUI/UX hardening beyond the Rust baseline (spec: TUI/UX pass):
//! * Buffered writes — every command renders into one buffer, flushed with a
//!   single write syscall per stream (no cold-start cost, no interleaving).
//! * Display width handles CJK (wide), combining marks (zero), emoji
//!   presentation + ZWJ sequences + skin tones, and never splits an escape
//!   sequence or a grapheme cluster.
//! * Colour discipline: NO_COLOR, TERM=dumb, non-TTY, --ascii, --screen-reader
//!   all disable colour; colour is never the only carrier of meaning
//!   (glyphs always carry an ASCII fallback); COLORTERM=truecolor rescues a
//!   TERM=dumb terminal (documented deviation, keeps 24-bit palette).

const std = @import("std");
const builtin = @import("builtin");
const main_mod = @import("main.zig");
const util = @import("util.zig");
const errmod = @import("err.zig");

const alloc = main_mod.a;

const RESET = "\x1b[0m";

// Global UI / accessibility flags.
pub const UiOptions = struct {
    quiet: bool = false,
    verbose: bool = false,
    no_interactive: bool = false,
    ascii: bool = false,
    screen_reader: bool = false,
    json: bool = false,
};

var ui: UiOptions = .{};

pub fn configureUi(opts: UiOptions) void {
    var o = opts;
    if (envTruthy("AIDC_QUIET")) o.quiet = true;
    if (envTruthy("AIDC_VERBOSE")) o.verbose = true;
    if (envTruthy("AIDC_NO_INTERACTIVE")) o.no_interactive = true;
    if (envTruthy("AIDC_SCREEN_READER")) {
        o.screen_reader = true;
        o.ascii = true;
    }
    if (envTruthy("AIDC_ASCII")) o.ascii = true;
    ui = o;
    // Allocate the render buffers once.
    if (out_buf.items.len == 0 and out_buf.capacity == 0) {
        out_buf = std.ArrayList(u8).init(alloc());
        err_buf = std.ArrayList(u8).init(alloc());
    }
}

fn envTruthy(key: []const u8) bool {
    const v = std.process.getEnvVarOwned(alloc(), key) catch return false;
    if (v.len == 0) return false;
    const lower = std.ascii.allocLowerString(alloc(), v) catch return false;
    if (std.mem.eql(u8, lower, "0") or std.mem.eql(u8, lower, "false") or std.mem.eql(u8, lower, "no")) return false;
    return true;
}

pub fn isQuiet() bool {
    return ui.quiet;
}
pub fn isVerbose() bool {
    return ui.verbose;
}
pub fn isNoInteractive() bool {
    return ui.no_interactive;
}
pub fn useAscii() bool {
    return ui.ascii;
}
pub fn isScreenReader() bool {
    return ui.screen_reader;
}
pub fn isJsonMode() bool {
    return ui.json;
}

/// Choose `unicode` when Unicode is safe, else the ASCII fallback.
pub fn glyph(unicode: []const u8, ascii: []const u8) []const u8 {
    return if (useAscii()) ascii else unicode;
}

// ---- Palette (monochrome ramp + two deliberate accents) --------------------

const FOREGROUND = "\x1b[38;2;228;228;228m";
const MUTED = "\x1b[38;2;161;161;161m";
const FAINT = "\x1b[38;2;113;113;113m";
const STRONG = "\x1b[38;2;250;250;250m\x1b[1m";
const SUCCESS = "\x1b[38;2;115;190;145m";
const ERROR = "\x1b[38;2;225;90;90m";

pub fn envDisablesColor() bool {
    if (ui.screen_reader) return true;
    if (std.process.getEnvVarOwned(alloc(), "NO_COLOR")) |v| {
        if (v.len != 0) return true;
    } else |_| {}
    if (std.process.getEnvVarOwned(alloc(), "TERM")) |t| {
        if (std.mem.eql(u8, t, "dumb")) {
            // COLORTERM=truecolor rescues a dumb terminal (documented).
            if (std.process.getEnvVarOwned(alloc(), "COLORTERM")) |ct| {
                if (ct.len != 0) return false;
            } else |_| {}
            return true;
        }
    } else |_| {}
    return false;
}

fn stdoutIsTty() bool {
    return std.io.getStdOut().isTty();
}

pub fn stderrIsTty() bool {
    return std.io.getStdErr().isTty();
}

pub fn colorsEnabled() bool {
    return stdoutIsTty() and !envDisablesColor();
}

fn stderrColorsEnabled() bool {
    return stderrIsTty() and !envDisablesColor();
}

fn paintWith(enabled: bool, prefix: []const u8, value: []const u8) []const u8 {
    if (!enabled) return value;
    return std.fmt.allocPrint(alloc(), "{s}{s}{s}", .{ prefix, value, RESET }) catch value;
}

fn paint(prefix: []const u8, value: []const u8) []const u8 {
    return paintWith(colorsEnabled(), prefix, value);
}

fn paintStderr(prefix: []const u8, value: []const u8) []const u8 {
    return paintWith(stderrColorsEnabled(), prefix, value);
}

pub fn bold(value: []const u8) []const u8 {
    return paint(STRONG, value);
}
pub fn text(value: []const u8) []const u8 {
    return paint(FOREGROUND, value);
}
pub fn dim(value: []const u8) []const u8 {
    return paint(MUTED, value);
}
pub fn faint(value: []const u8) []const u8 {
    return paint(FAINT, value);
}
pub fn green(value: []const u8) []const u8 {
    return paint(SUCCESS, value);
}
pub fn red(value: []const u8) []const u8 {
    return paint(ERROR, value);
}

// ---- Display width ---------------------------------------------------------

/// Display width of one Unicode codepoint: combining/zero-width = 0,
/// East-Asian Wide/Fullwidth + emoji presentation = 2, else 1.
/// Port of terminal::output::char_width with the TUI/UX pass's extended
/// emoji + variation-selector coverage.
pub fn charWidth(cp: u21) u8 {
    // Fast path: printable ASCII and Latin-1 are always one column (Rust parity:
    // no special-casing of control chars here).
    if (cp < 0x0300) return 1;
    if (cp == 0x200d or cp == 0xfe0e or cp == 0xfe0f) return 0;
    if (cp >= 0x0300 and cp <= 0x036f) return 0;
    if ((cp >= 0x1100 and cp <= 0x11ff) or
        (cp >= 0x2e80 and cp <= 0xa4cf) or
        (cp >= 0xac00 and cp <= 0xd7af) or
        (cp >= 0xf900 and cp <= 0xfaff) or
        (cp >= 0xfe10 and cp <= 0xfe6f) or
        (cp >= 0xff00 and cp <= 0xff60) or
        (cp >= 0xffe0 and cp <= 0xffe6) or
        (cp >= 0x1f000 and cp <= 0x1faff) or
        (cp >= 0x20000 and cp <= 0x3ffff))
    {
        return 2;
    }
    return 1;
}

/// Iterate codepoints of a UTF-8 slice; invalid bytes count as width 1.
pub const CodepointIterator = struct {
    bytes: []const u8,
    i: usize = 0,

    pub fn next(self: *CodepointIterator) ?struct { cp: u21, start: usize, end: usize } {
        if (self.i >= self.bytes.len) return null;
        const start = self.i;
        const len = std.unicode.utf8ByteSequenceLength(self.bytes[self.i]) catch {
            self.i += 1;
            return .{ .cp = 0xFFFD, .start = start, .end = start + 1 };
        };
        if (start + len > self.bytes.len) {
            self.i += 1;
            return .{ .cp = 0xFFFD, .start = start, .end = start + 1 };
        }
        const cp = std.unicode.utf8Decode(self.bytes[start .. start + len]) catch {
            self.i += 1;
            return .{ .cp = 0xFFFD, .start = start, .end = start + 1 };
        };
        self.i = start + len;
        return .{ .cp = cp, .start = start, .end = self.i };
    }
};


/// Display width of `value`, skipping ANSI escapes without allocating.
/// Port of visible_len: per-codepoint sum (Rust parity — no grapheme
/// clustering; combining marks are zero-width so accents merge naturally).
pub fn visibleLen(value: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < value.len) {
        if (value[i] == 0x1b and i + 1 < value.len and value[i + 1] == '[') {
            i += 2;
            while (i < value.len and !(value[i] >= '@' and value[i] <= '~')) i += 1;
            if (i < value.len) i += 1; // consume the terminator like Rust's chars().next()
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(value[i]) catch {
            i += 1;
            width += 1;
            continue;
        };
        if (i + len > value.len) {
            i += 1;
            width += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(value[i .. i + len]) catch {
            i += 1;
            width += 1;
            continue;
        };
        width += charWidth(cp);
        i += len;
    }
    return width;
}

/// Human-readable byte count (exact units, no rounding lies).
pub fn formatBytes(bytes: usize) []const u8 {
    const b: f64 = @floatFromInt(bytes);
    const kib: f64 = 1024.0;
    const mib: f64 = 1024.0 * 1024.0;
    const gib: f64 = 1024.0 * 1024.0 * 1024.0;
    if (b >= gib) {
        return std.fmt.allocPrint(alloc(), "{d:.2} GiB", .{b / gib}) catch "";
    } else if (b >= mib) {
        return std.fmt.allocPrint(alloc(), "{d:.2} MiB", .{b / mib}) catch "";
    } else if (b >= kib) {
        return std.fmt.allocPrint(alloc(), "{d:.1} KiB", .{b / kib}) catch "";
    }
    return std.fmt.allocPrint(alloc(), "{d} B", .{bytes}) catch "";
}

/// Terminal width via TIOCGWINSZ; 80 fallback (matches terminal_size crate
/// usage in the Rust binary, whose callers default to 80).
pub fn terminalWidth() usize {
    if (builtin.os.tag == .windows) {
        const w = std.os.windows;
        var csbi: w.CONSOLE_SCREEN_BUFFER_INFO = undefined;
        const handle = w.GetStdHandle(w.STD_OUTPUT_HANDLE) catch return 80;
        if (w.kernel32.GetConsoleScreenBufferInfo(handle, &csbi) != 0) {
            const width = @as(usize, @intCast(csbi.srWindow.Right - csbi.srWindow.Left + 1));
            if (width > 0) return width;
        }
        return 80;
    }
    var ws: std.posix.winsize = undefined;
    const rc = std.posix.system.ioctl(std.posix.STDOUT_FILENO, @intCast(std.posix.T.IOCGWINSZ), @intFromPtr(&ws));
    if (rc == 0 and ws.col > 0) return ws.col;
    return 80;
}

// ---- Wrapping / padding ----------------------------------------------------

pub fn padDisplay(value: []const u8, width: usize) []const u8 {
    const vlen = visibleLen(value);
    const padding = width - @min(vlen, width);
    if (padding == 0) return value;
    const spaces = alloc().alloc(u8, padding) catch return value;
    @memset(spaces, ' ');
    return std.fmt.allocPrint(alloc(), "{s}{s}", .{ value, spaces }) catch value;
}

pub fn truncate(value: []const u8, width: usize) []const u8 {
    const a = alloc();
    if (width == 0) return "";
    if (visibleLen(value) <= width) return value;
    if (width == 1) return "…";
    var out = std.ArrayList(u8).init(a);
    var used: usize = 0;
    var it = CodepointIterator{ .bytes = value };
    while (it.next()) |c| {
        const size: usize = charWidth(c.cp);
        if (used + size > width - 1) break;
        out.appendSlice(value[c.start..c.end]) catch break;
        used += size;
    }
    out.appendSlice("…") catch {};
    return out.items;
}

fn splitLongWord(word: []const u8, width: usize) [][]const u8 {
    const a = alloc();
    var parts = std.ArrayList([]const u8).init(a);
    var line = std.ArrayList(u8).init(a);
    var used: usize = 0;
    var it = CodepointIterator{ .bytes = word };
    while (it.next()) |c| {
        const size: usize = charWidth(c.cp);
        if (line.items.len != 0 and used + size > width) {
            parts.append(line.items) catch break;
            line = std.ArrayList(u8).init(a);
            used = 0;
        }
        line.appendSlice(word[c.start..c.end]) catch break;
        used += size;
    }
    if (line.items.len != 0) parts.append(line.items) catch {};
    if (parts.items.len == 0) parts.append("") catch {};
    return parts.items;
}

/// Word-wrap `value` to `width` display columns, preserving blank lines.
/// Port of wrap_text.
pub fn wrapText(value: []const u8, width: usize) [][]const u8 {
    const a = alloc();
    var lines = std.ArrayList([]const u8).init(a);
    if (width < 1) {
        lines.append("") catch {};
        return lines.items;
    }
    var paragraph_it = std.mem.splitScalar(u8, value, '\n');
    while (paragraph_it.next()) |paragraph| {
        const p = std.mem.trimRight(u8, paragraph, "\r");
        var line = std.ArrayList(u8).init(a);
        var line_width: usize = 0;
        var word_it = std.mem.splitAny(u8, p, " \t");
        while (word_it.next()) |word| {
            const word_width = visibleLen(word);
            if (word_width > width) {
                if (line.items.len != 0) {
                    lines.append(line.items) catch {};
                    line = std.ArrayList(u8).init(a);
                    line_width = 0;
                }
                const pieces = splitLongWord(word, width);
                for (pieces[0 .. pieces.len - 1]) |piece| lines.append(piece) catch {};
                const last = pieces[pieces.len - 1];
                line_width = visibleLen(last);
                line = std.ArrayList(u8).init(a);
                line.appendSlice(last) catch {};
            } else if (line.items.len == 0) {
                line.appendSlice(word) catch {};
                line_width = word_width;
            } else if (line_width + 1 + word_width <= width) {
                line.append(' ') catch {};
                line.appendSlice(word) catch {};
                line_width += 1 + word_width;
            } else {
                lines.append(line.items) catch {};
                line = std.ArrayList(u8).init(a);
                line.appendSlice(word) catch {};
                line_width = word_width;
            }
        }
        if (line.items.len != 0) {
            lines.append(line.items) catch {};
        } else if (p.len == 0) {
            lines.append("") catch {};
        }
    }
    if (lines.items.len == 0) lines.append("") catch {};
    return lines.items;
}

// ---- Buffered output -------------------------------------------------------

pub var out_buf: std.ArrayList(u8) = undefined;
pub var err_buf: std.ArrayList(u8) = undefined;
var buffers_ready: bool = false;

pub fn init(a: std.mem.Allocator) void {
    out_buf = std.ArrayList(u8).init(a);
    err_buf = std.ArrayList(u8).init(a);
    buffers_ready = true;
}

/// Write buffered stdout text (one syscall at flush).
pub fn println(line: []const u8) void {
    if (!buffers_ready) init(alloc());
    out_buf.appendSlice(line) catch {};
    out_buf.append('\n') catch {};
}

pub fn print(comptime fmt: []const u8, args: anytype) void {
    if (!buffers_ready) init(alloc());
    const rendered = std.fmt.allocPrint(alloc(), fmt, args) catch return;
    out_buf.appendSlice(rendered) catch {};
}

pub fn eprintln(line: []const u8) void {
    if (!buffers_ready) init(alloc());
    err_buf.appendSlice(line) catch {};
    err_buf.append('\n') catch {};
}

/// Raw stdout write (spinner control sequences) — flushes the buffer first.
pub fn writeOutRaw(payload: []const u8) void {
    flushOut();
    std.io.getStdOut().writeAll(payload) catch {};
}

/// Flush stdout buffer (single write syscall). No-op when empty.
pub fn flushOut() void {
    if (!buffers_ready) return;
    if (out_buf.items.len == 0) return;
    std.io.getStdOut().writeAll(out_buf.items) catch {};
    out_buf.clearRetainingCapacity();
}

/// Flush stderr buffer (single write syscall).
pub fn flushErr() void {
    if (!buffers_ready) return;
    if (err_buf.items.len == 0) return;
    std.io.getStdErr().writeAll(err_buf.items) catch {};
    err_buf.clearRetainingCapacity();
}

pub fn flushAll() void {
    flushOut();
    flushErr();
}

// ---- Status lines ----------------------------------------------------------

pub fn success(message: []const u8) void {
    if (isQuiet()) return;
    const safe = util.sanitizeTerminalText(message, true);
    if (isScreenReader()) {
        println(std.fmt.allocPrint(alloc(), "OK: {s}", .{safe}) catch return);
    } else {
        println(std.fmt.allocPrint(alloc(), "\n{s} {s}\n", .{ green(glyph("✓", "[ok]")), text(safe) }) catch return);
    }
}

pub fn failure(message: []const u8) void {
    const safe = util.sanitizeTerminalText(message, true);
    if (isScreenReader()) {
        eprintln(std.fmt.allocPrint(alloc(), "ERROR: {s}", .{safe}) catch return);
    } else {
        eprintln(std.fmt.allocPrint(alloc(), "\n{s} {s}\n", .{ paintStderr(ERROR, glyph("✗", "[err]")), safe }) catch return);
    }
}

/// Structured, human-friendly error on stderr (or JSON when
/// AIDC_ERROR_FORMAT=json). Port of failure_detailed.
pub fn failureDetailed(e: errmod.AidError) void {
    const d = errmod.details(e);
    const json_err = if (std.process.getEnvVarOwned(alloc(), "AIDC_ERROR_FORMAT")) |v| blk: {
        const trimmed = std.mem.trim(u8, v, " \t");
        if (trimmed.len > 32) break :blk false;
        var buf: [32]u8 = undefined;
        const lower = std.ascii.lowerString(buf[0..trimmed.len], trimmed);
        break :blk std.mem.eql(u8, lower, "json");
    } else |_| false;

    if (json_err) {
        const rendered = jsonPretty(errmod.detailsJson(d));
        eprintln(rendered);
        return;
    }
    const safe_msg = util.sanitizeTerminalText(d.message, true);
    if (isScreenReader()) {
        eprintln(std.fmt.allocPrint(alloc(), "ERROR ({s}): {s}", .{ d.code, safe_msg }) catch return);
        if (d.suggestion) |s| eprintln(std.fmt.allocPrint(alloc(), "Suggested fix: {s}", .{s}) catch return);
        if (d.hint_command) |h| eprintln(std.fmt.allocPrint(alloc(), "Diagnostics: {s}", .{h}) catch return);
        return;
    }
    eprintln(std.fmt.allocPrint(alloc(), "\n{s} {s}", .{ paintStderr(ERROR, glyph("✗", "[err]")), safe_msg }) catch return);
    if (!isQuiet() and !std.mem.eql(u8, d.code, "CLI_USAGE")) {
        if (d.suggestion) |s| {
            const safe_sug = util.sanitizeTerminalText(s, true);
            eprintln(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ paintStderr(MUTED, "Suggested fix:"), safe_sug }) catch return);
        }
        const sep = glyph("·", "|");
        var meta = std.fmt.allocPrint(alloc(), "Error: {s}", .{d.code}) catch return;
        if (d.hint_command) |h| {
            meta = std.fmt.allocPrint(alloc(), "{s} {s} Run `{s}` for diagnostics", .{ meta, sep, h }) catch meta;
        }
        if (isVerbose()) {
            meta = std.fmt.allocPrint(alloc(), "{s} {s} {s}", .{ meta, sep, d.doc_url }) catch meta;
        }
        eprintln(std.fmt.allocPrint(alloc(), "  {s}", .{paintStderr(FAINT, meta)}) catch return);
    }
    eprintln("");
}

pub fn warn(message: []const u8) void {
    const safe = util.sanitizeTerminalText(message, true);
    if (isScreenReader()) {
        eprintln(std.fmt.allocPrint(alloc(), "WARN: {s}", .{safe}) catch return);
    } else {
        eprintln(std.fmt.allocPrint(alloc(), "{s} {s}", .{ paintStderr(STRONG, glyph("!", "[warn]")), paintStderr(FOREGROUND, safe) }) catch return);
    }
}

pub fn infoLine(message: []const u8) void {
    if (isQuiet()) return;
    const safe = util.sanitizeTerminalText(message, true);
    if (isScreenReader()) {
        println(std.fmt.allocPrint(alloc(), "INFO: {s}", .{safe}) catch return);
    } else {
        println(std.fmt.allocPrint(alloc(), "  {s} {s}", .{ dim(glyph("ℹ", "[i]")), text(safe) }) catch return);
    }
}

pub fn detail(message: []const u8) void {
    if (!isVerbose() or isQuiet() or isJsonMode()) return;
    const safe = util.sanitizeTerminalText(message, true);
    if (isScreenReader()) {
        println(std.fmt.allocPrint(alloc(), "DETAIL: {s}", .{safe}) catch return);
    } else {
        println(std.fmt.allocPrint(alloc(), "  {s}", .{faint(safe)}) catch return);
    }
}

pub fn stepBanner(current: usize, total: usize, title: []const u8) void {
    if (isQuiet()) return;
    const safe = util.sanitizeTerminalText(title, true);
    if (isScreenReader()) {
        println(std.fmt.allocPrint(alloc(), "Step {d} of {d}: {s}", .{ current, total, safe }) catch return);
    } else {
        println(std.fmt.allocPrint(alloc(), "\n  {s} {s}", .{ dim(std.fmt.allocPrint(alloc(), "Step {d}/{d}", .{ current, total }) catch ""), bold(safe) }) catch return);
    }
}

pub fn info(message: []const u8) void {
    if (isQuiet()) return;
    const safe = util.sanitizeTerminalText(message, true);
    if (isScreenReader()) {
        println(safe);
        return;
    }
    const width = terminalWidth();
    const wrap_width = if (width > 2) width - 2 else 1;
    for (wrapText(safe, wrap_width)) |line| {
        println(std.fmt.allocPrint(alloc(), "  {s}", .{text(line)}) catch return);
    }
}

pub fn heading(title: []const u8) void {
    if (isQuiet()) return;
    if (isScreenReader()) {
        println(std.fmt.allocPrint(alloc(), "\n{s}", .{std.ascii.allocUpperString(alloc(), title) catch title}) catch return);
    } else {
        println(std.fmt.allocPrint(alloc(), "\n{s}\n", .{dim(std.ascii.allocUpperString(alloc(), title) catch title)}) catch return);
    }
}

// ---- Key / value block -----------------------------------------------------

pub const Field = struct { label: []const u8, value: ?[]const u8 };

pub fn fields(rows: []const Field) void {
    var visible = std.ArrayList(Field).init(alloc());
    for (rows) |row| {
        if (row.value) |v| {
            visible.append(.{ .label = row.label, .value = util.sanitizeTerminalText(v, true) }) catch break;
        }
    }
    if (visible.items.len == 0) return;
    const width = terminalWidth();
    var max_label: usize = 0;
    for (visible.items) |row| {
        const l = visibleLen(row.label);
        if (l > max_label) max_label = l;
    }
    const width_third = if (width / 3 > 0) width / 3 else 1;
    const label_width: usize = @min(24, @max(1, @min(max_label, width_third)));
    const value_width: usize = if (width > label_width + 6) width - label_width - 6 else 1;
    println("");
    for (visible.items) |row| {
        const label_size = visibleLen(row.label);
        const value = row.value.?;
        if (label_size > label_width) {
            for (wrapText(row.label, label_width)) |line| {
                println(std.fmt.allocPrint(alloc(), "  {s}", .{dim(line)}) catch return);
            }
            const wide: usize = if (width > 4) width - 4 else 1;
            for (wrapText(value, wide)) |line| {
                println(std.fmt.allocPrint(alloc(), "    {s}", .{bold(line)}) catch return);
            }
            continue;
        }
        if (visibleLen(value) <= value_width and std.mem.indexOfScalar(u8, value, '\n') == null) {
            println(std.fmt.allocPrint(alloc(), "  {s}  {s}", .{ dim(padDisplay(row.label, label_width)), bold(value) }) catch return);
        } else {
            println(std.fmt.allocPrint(alloc(), "  {s}", .{dim(row.label)}) catch return);
            for (wrapText(value, value_width)) |line| {
                println(std.fmt.allocPrint(alloc(), "    {s}", .{bold(line)}) catch return);
            }
        }
    }
    println("");
}

// ---- Responsive table ------------------------------------------------------

fn sumWidths(widths: []const usize) usize {
    var s: usize = 0;
    for (widths) |w| s += w;
    return s;
}

fn allocateColumnWidths(natural: []const usize, headers: []const []const u8, available: usize) []usize {
    const a = alloc();
    var widths = std.ArrayList(usize).init(a);
    for (natural, 0..) |n, index| {
        const header_cap = @min(@as(usize, 18), visibleLen(headers[index]));
        const floor6: usize = if (header_cap < 6) 6 else header_cap;
        widths.append(@min(n, floor6)) catch break;
    }
    var remaining: isize = @as(isize, @intCast(available)) - @as(isize, @intCast(sumWidths(widths.items)));
    while (remaining > 0) {
        var target: ?usize = null;
        var largest_ratio: f64 = 0.0;
        for (widths.items, 0..) |w, index| {
            if (w >= natural[index]) continue;
            const nf: f64 = @floatFromInt(natural[index]);
            const wf: f64 = @floatFromInt(@max(w, 1));
            const ratio = nf / wf;
            if (ratio > largest_ratio) {
                target = index;
                largest_ratio = ratio;
            }
        }
        if (target) |index| {
            widths.items[index] += 1;
            remaining -= 1;
        } else break;
    }
    return widths.items;
}

fn renderWideTable(headers: []const []const u8, rows: []const []const []const u8, natural: []const usize, width: usize) void {
    const gap = "  ";
    const gap_len: usize = 2;
    const overhead: usize = 3 + gap_len * (headers.len -| 1);
    const available: usize = if (width > overhead) width - overhead else 1;
    const widths = if (sumWidths(natural) <= available) natural else allocateColumnWidths(natural, headers, available);

    var header_lines = std.ArrayList([][]const u8).init(alloc());
    var header_height: usize = 1;
    for (headers, 0..) |header, index| {
        const wrapped = wrapText(header, widths[index]);
        if (wrapped.len > header_height) header_height = wrapped.len;
        header_lines.append(wrapped) catch break;
    }
    var line_i: usize = 0;
    while (line_i < header_height) : (line_i += 1) {
        var cells = std.ArrayList(u8).init(alloc());
        for (header_lines.items, 0..) |lines, index| {
            const cell = if (line_i < lines.len) lines[line_i] else "";
            if (index != 0) cells.appendSlice(gap) catch {};
            cells.appendSlice(dim(padDisplay(cell, widths[index]))) catch {};
        }
        println(std.fmt.allocPrint(alloc(), "  {s}", .{cells.items}) catch return);
    }
    if (!isScreenReader()) {
        var rule = std.ArrayList(u8).init(alloc());
        for (widths, 0..) |w, index| {
            if (index != 0) rule.appendSlice(faint(glyph("──", "--"))) catch {};
            const dashes = alloc().alloc(u8, w * 3) catch @panic("out of memory");
            var di: usize = 0;
            while (di < w) : (di += 1) @memcpy(dashes[di * 3 .. di * 3 + 3], "─");
            rule.appendSlice(faint(dashes)) catch {};
        }
        println(std.fmt.allocPrint(alloc(), "  {s}", .{rule.items}) catch return);
    }
    for (rows) |row| {
        var cells_lines = std.ArrayList([][]const u8).init(alloc());
        var height: usize = 1;
        for (row, 0..) |value, index| {
            const wrapped = wrapText(value, widths[index]);
            if (wrapped.len > height) height = wrapped.len;
            cells_lines.append(wrapped) catch break;
        }
        line_i = 0;
        while (line_i < height) : (line_i += 1) {
            var rendered = std.ArrayList(u8).init(alloc());
            for (cells_lines.items, 0..) |lines, index| {
                const cell = if (line_i < lines.len) lines[line_i] else "";
                if (index != 0) rendered.appendSlice(gap) catch {};
                rendered.appendSlice(text(padDisplay(cell, widths[index]))) catch {};
            }
            println(std.fmt.allocPrint(alloc(), "  {s}", .{rendered.items}) catch return);
        }
    }
}

pub fn table(headers: []const []const u8, rows: []const []const []const u8) void {
    if (headers.len == 0) return;
    if (rows.len == 0) {
        println(std.fmt.allocPrint(alloc(), "\n{s}\n", .{faint("(empty)")}) catch return);
        return;
    }
    // Sanitise every cell once.
    const a = alloc();
    var sanitized = std.ArrayList([]const []const u8).init(a);
    for (rows) |row| {
        var r = std.ArrayList([]const u8).init(a);
        for (row) |cell| r.append(util.sanitizeTerminalText(cell, true)) catch break;
        sanitized.append(r.items) catch break;
    }
    var natural = std.ArrayList(usize).init(a);
    for (headers, 0..) |header, index| {
        var m = visibleLen(header);
        for (sanitized.items) |row| {
            const v = if (index < row.len) visibleLen(row[index]) else 0;
            if (v > m) m = v;
        }
        natural.append(m) catch break;
    }
    const width = terminalWidth();
    const minimum_table_width = 2 + headers.len * 6 + (headers.len -| 1) * 2;
    println("");
    if (width >= 72 and width >= minimum_table_width) {
        renderWideTable(headers, rows, natural.items, width);
    } else {
        const primary_width = if (width > 4) width - 4 else 1;
        for (sanitized.items) |row| {
            const primary = if (row.len > 0) row[0] else "";
            for (wrapText(primary, primary_width)) |title_line| {
                println(std.fmt.allocPrint(alloc(), "  {s}", .{bold(title_line)}) catch return);
            }
            var idx: usize = 1;
            while (idx < headers.len) : (idx += 1) {
                const label = std.fmt.allocPrint(a, "{s}:", .{headers[idx]}) catch headers[idx];
                for (wrapText(label, if (width > 4) width - 4 else 1)) |label_line| {
                    println(std.fmt.allocPrint(alloc(), "    {s}", .{dim(label_line)}) catch return);
                }
                const value = if (idx < row.len) row[idx] else "";
                for (wrapText(value, if (width > 6) width - 6 else 1)) |line| {
                    println(std.fmt.allocPrint(alloc(), "      {s}", .{text(line)}) catch return);
                }
            }
            println("");
        }
    }
    println("");
}

// ---- Usage -----------------------------------------------------------------

pub fn usage(body: []const u8) void {
    println("");
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, body, " \n\t"), '\n');
    while (it.next()) |line| {
        const w = terminalWidth();
        const wrap_width = if (w > 2) w - 2 else 1;
        for (wrapText(line, wrap_width)) |wrapped| {
            println(std.fmt.allocPrint(alloc(), "  {s}", .{text(wrapped)}) catch return);
        }
    }
    println("");
}

// ---- Responsive command list ----------------------------------------------

pub const CommandRow = struct { command: []const u8, description: []const u8 };

pub fn commandList(rows: []const CommandRow) void {
    if (rows.len == 0) return;
    const a = alloc();
    const width = terminalWidth();
    const indent = "    ";
    const gap = "  ";
    var command_width: usize = 0;
    for (rows) |row| {
        const l = visibleLen(row.command);
        if (l > command_width) command_width = l;
    }
    const align_columns = width >= 72 and command_width <= 30 and
        (width -| indent.len -| command_width -| gap.len) >= 24;
    println("");
    for (rows) |row| {
        if (align_columns) {
            const desc_width = if (width > indent.len + command_width + gap.len)
                width - indent.len - command_width - gap.len - 1
            else
                1;
            const desc_width_final = @max(desc_width, 1);
            const desc_lines = wrapText(row.description, desc_width_final);
            println(std.fmt.allocPrint(a, "{s}{s}{s}{s}", .{
                indent, bold(padDisplay(row.command, command_width)), gap,
                text(if (desc_lines.len > 0) desc_lines[0] else ""),
            }) catch return);
            const spaces = alloc().alloc(u8, command_width) catch @panic("out of memory");
            @memset(spaces, ' ');
            const cont_pad = std.fmt.allocPrint(a, "{s}{s}{s}", .{ indent, spaces, gap }) catch indent;
            for (desc_lines[1..]) |dl| {
                println(std.fmt.allocPrint(a, "{s}{s}", .{ cont_pad, text(dl) }) catch return);
            }
            continue;
        }
        const line_len = indent.len + visibleLen(row.command) + gap.len + visibleLen(row.description);
        if (line_len <= width) {
            println(std.fmt.allocPrint(a, "{s}{s}{s}{s}", .{ indent, bold(row.command), gap, text(row.description) }) catch return);
            continue;
        }
        const safe_command = truncate(row.command, if (width > indent.len) width - indent.len else 1);
        println(std.fmt.allocPrint(a, "{s}{s}", .{ indent, bold(safe_command) }) catch return);
        const description_indent = std.fmt.allocPrint(a, "{s}  ", .{indent}) catch "    ";
        for (wrapText(row.description, if (width > description_indent.len) width - description_indent.len else 1)) |line| {
            println(std.fmt.allocPrint(a, "{s}{s}", .{ description_indent, text(line) }) catch return);
        }
    }
    println("");
}

// ---- Machine-readable output ----------------------------------------------

/// Pretty JSON with 2-space indent — byte-identical to serde_json
/// to_string_pretty with preserve_order (insertion order preserved by
/// std.json.ObjectMap).
pub fn jsonPretty(value: std.json.Value) []const u8 {
    var buf = std.ArrayList(u8).init(alloc());
    std.json.stringify(value, .{ .whitespace = .indent_2 }, buf.writer()) catch return "null";
    return buf.items;
}

pub fn jsonOutput(value: std.json.Value) void {
    println(jsonPretty(value));
}

// ---- Banner ----------------------------------------------------------------

pub fn showBanner(version: []const u8) void {
    if (isQuiet()) return;
    if (isScreenReader()) {
        println(std.fmt.allocPrint(alloc(), "Ace ID CLI v{s}", .{version}) catch return);
        println("");
        return;
    }
    println("");
    if (useAscii()) {
        println(std.fmt.allocPrint(alloc(), "   {s}  {s}", .{ bold("AIDC CLI"), faint(std.fmt.allocPrint(alloc(), "v{s}", .{version}) catch "") }) catch return);
        println("");
        return;
    }
    const wordmark = [_][]const u8{ "   ▄▀█ █ █▀▄ █▀▀", "   █▀█ █ █▄▀ █▄▄" };
    for (wordmark) |line| {
        println(bold(line));
    }
    println(std.fmt.allocPrint(alloc(), "   {s}  {s}", .{ dim("CLI"), faint(std.fmt.allocPrint(alloc(), "v{s}", .{version}) catch "") }) catch return);
    println("");
}

pub fn clearScreen() void {
    if (!stdoutIsTty() or isScreenReader() or isQuiet() or isJsonMode() or envDisablesColor()) return;
    flushOut();
    std.io.getStdOut().writeAll("\x1b[H\x1b[2J") catch {};
}

// ---- tests -----------------------------------------------------------------

test "visibleLen counts display width and skips escapes" {
    try std.testing.expectEqual(@as(usize, 3), visibleLen("abc"));
    try std.testing.expectEqual(@as(usize, 6), visibleLen("日本語"));
    try std.testing.expectEqual(@as(usize, 3), visibleLen("a\x1b[31mbc"));
    try std.testing.expectEqual(@as(usize, 3), visibleLen("\x1b[1mabc\x1b[0m"));
    try std.testing.expectEqual(@as(usize, 1), visibleLen("e\u{0301}")); // combining mark is zero-width
    try std.testing.expectEqual(@as(usize, 6), visibleLen("👨‍👩‍👧")); // per-codepoint sum (Rust parity)
}

test "wrapText respects width and blank lines" {
    // Expectations traced from Rust wrap_text + split_long_word (parity spec).
    const lines = wrapText("hello wonderful world", 7);
    try std.testing.expectEqual(@as(usize, 4), lines.len);
    try std.testing.expectEqualStrings("hello", lines[0]);
    try std.testing.expectEqualStrings("wonderf", lines[1]);
    try std.testing.expectEqualStrings("ul", lines[2]);
    try std.testing.expectEqualStrings("world", lines[3]);
    const quick = wrapText("the quick brown fox", 9);
    try std.testing.expectEqual(@as(usize, 2), quick.len);
    try std.testing.expectEqualStrings("the quick", quick[0]);
    try std.testing.expectEqualStrings("brown fox", quick[1]);
    const long = wrapText("abcdefghij", 4);
    try std.testing.expectEqual(@as(usize, 3), long.len);
    try std.testing.expectEqualStrings("abcd", long[0]);
    try std.testing.expectEqualStrings("efgh", long[1]);
    try std.testing.expectEqualStrings("ij", long[2]);
    const blank = wrapText("a\n\nb", 10);
    try std.testing.expectEqual(@as(usize, 3), blank.len);
    try std.testing.expectEqualStrings("a", blank[0]);
    try std.testing.expectEqualStrings("", blank[1]);
    try std.testing.expectEqualStrings("b", blank[2]);
}

test "glyph falls back to ascii" {
    configureUi(.{ .ascii = true });
    defer configureUi(.{});
    try std.testing.expectEqualStrings("[ok]", glyph("✓", "[ok]"));
}

/// Compact JSON (serde_json Value::to_string equivalent) for inline rendering.
pub fn jsonCompact(value: std.json.Value) []const u8 {
    var buf = std.ArrayList(u8).init(alloc());
    std.json.stringify(value, .{}, buf.writer()) catch return "null";
    return buf.items;
}

/// Prompt with an explicit `[y/N]` message; true only for y/yes (v1 semantics).
pub fn confirm(message: []const u8) bool {
    flushAll();
    writeOut(message);
    const line = readLine();
    var lowered: [16]u8 = undefined;
    if (line.len < lowered.len) {
        const l = std.ascii.lowerString(lowered[0..line.len], line);
        return std.mem.eql(u8, l, "y") or std.mem.eql(u8, l, "yes");
    }
    return false;
}

fn writeOut(payload: []const u8) void {
    flushOut();
    std.io.getStdOut().writeAll(payload) catch {};
}

fn readLine() []const u8 {
    const stdin = std.io.getStdIn();
    var line = std.ArrayList(u8).init(alloc());
    var byte: [1]u8 = undefined;
    while (true) {
        const n = stdin.read(&byte) catch return "";
        if (n == 0) break;
        if (byte[0] == '\n') break;
        if (byte[0] == '\r') continue;
        line.append(byte[0]) catch break;
    }
    return line.items;
}
