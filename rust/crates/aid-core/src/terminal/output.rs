//! Terminal output primitives: palette, text wrapping and layout blocks.
//!
//! These are behavioural ports of `src/ui/{colors,format,banner}.js` from v1 so
//! that v2 renders the same blocks: status lines, key/value fields, responsive
//! tables and the command list.

use std::io::{IsTerminal, Write};
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::OnceLock;

const RESET: &str = "\x1b[0m";

/* ── Global UI / accessibility flags ───── */

const FLAG_QUIET: u8 = 1 << 0;
const FLAG_VERBOSE: u8 = 1 << 1;
const FLAG_NO_INTERACTIVE: u8 = 1 << 2;
const FLAG_ASCII: u8 = 1 << 3;
const FLAG_SCREEN_READER: u8 = 1 << 4;
const FLAG_JSON: u8 = 1 << 5;

static UI_FLAGS: AtomicU8 = AtomicU8::new(0);

#[derive(Debug, Clone, Copy, Default)]
pub struct UiOptions {
    pub quiet: bool,
    pub verbose: bool,
    pub no_interactive: bool,
    pub ascii: bool,
    pub screen_reader: bool,
    pub json: bool,
}

fn env_flag_truthy(key: &str) -> bool {
    std::env::var(key)
        .map(|v| {
            let t = v.trim().to_ascii_lowercase();
            !t.is_empty() && t != "0" && t != "false" && t != "no"
        })
        .unwrap_or(false)
}

/// Apply runtime CLI/accessibility switches (merging environment variables).
pub fn configure_ui(opts: UiOptions) {
    let mut bits = 0u8;
    if opts.quiet || env_flag_truthy("AIDC_QUIET") {
        bits |= FLAG_QUIET;
    }
    if opts.verbose || env_flag_truthy("AIDC_VERBOSE") {
        bits |= FLAG_VERBOSE;
    }
    if opts.no_interactive || env_flag_truthy("AIDC_NO_INTERACTIVE") {
        bits |= FLAG_NO_INTERACTIVE;
    }
    let screen_reader = opts.screen_reader || env_flag_truthy("AIDC_SCREEN_READER");
    if screen_reader {
        bits |= FLAG_SCREEN_READER | FLAG_ASCII;
    }
    if opts.ascii || env_flag_truthy("AIDC_ASCII") {
        bits |= FLAG_ASCII;
    }
    if opts.json {
        bits |= FLAG_JSON;
    }
    UI_FLAGS.store(bits, Ordering::Relaxed);
}

pub fn is_quiet() -> bool {
    (UI_FLAGS.load(Ordering::Relaxed) & FLAG_QUIET) != 0
}

pub fn is_verbose() -> bool {
    (UI_FLAGS.load(Ordering::Relaxed) & FLAG_VERBOSE) != 0
}

pub fn is_no_interactive() -> bool {
    (UI_FLAGS.load(Ordering::Relaxed) & FLAG_NO_INTERACTIVE) != 0
}

pub fn use_ascii() -> bool {
    (UI_FLAGS.load(Ordering::Relaxed) & FLAG_ASCII) != 0
}

pub fn is_screen_reader() -> bool {
    (UI_FLAGS.load(Ordering::Relaxed) & FLAG_SCREEN_READER) != 0
}

pub fn is_json_mode() -> bool {
    (UI_FLAGS.load(Ordering::Relaxed) & FLAG_JSON) != 0
}

/// Choose `ascii` when ASCII or screen-reader mode is active, else `unicode`.
pub fn glyph(unicode: &'static str, ascii: &'static str) -> &'static str {
    if use_ascii() {
        ascii
    } else {
        unicode
    }
}

/// Format a byte count into a human-readable string (exact units, no rounding lies).
pub fn format_bytes(bytes: u64) -> String {
    const KIB: f64 = 1024.0;
    const MIB: f64 = 1024.0 * 1024.0;
    const GIB: f64 = 1024.0 * 1024.0 * 1024.0;
    let b = bytes as f64;
    if b >= GIB {
        format!("{:.2} GiB", b / GIB)
    } else if b >= MIB {
        format!("{:.2} MiB", b / MIB)
    } else if b >= KIB {
        format!("{:.1} KiB", b / KIB)
    } else {
        format!("{bytes} B")
    }
}

/* ── Palette ────────────────────────────── */

// A single neutral, hue-free ramp carries the whole interface: near-white for
// structure, a softer foreground for body text, then muted and faint steps for
// labels and rules. Colour is reserved for the two status exceptions below, so
// success and failure stay unmistakable without tinting ordinary output.
const FOREGROUND: &str = "\x1b[38;2;228;228;228m";
const MUTED: &str = "\x1b[38;2;161;161;161m";
const FAINT: &str = "\x1b[38;2;113;113;113m";
const STRONG: &str = "\x1b[38;2;250;250;250m\x1b[1m";

// The only two styles allowed a hue.
const SUCCESS: &str = "\x1b[38;2;115;190;145m";
const ERROR: &str = "\x1b[38;2;225;90;90m";

pub(crate) fn env_disables_color() -> bool {
    if is_screen_reader() {
        return true;
    }
    if std::env::var_os("NO_COLOR").is_some_and(|value| !value.is_empty()) {
        return true;
    }
    std::env::var("TERM")
        .map(|term| term == "dumb")
        .unwrap_or(false)
}

fn colors_enabled() -> bool {
    static IS_TTY: OnceLock<bool> = OnceLock::new();
    let tty = *IS_TTY.get_or_init(|| std::io::stdout().is_terminal());
    tty && !env_disables_color()
}

fn stderr_colors_enabled() -> bool {
    static IS_TTY: OnceLock<bool> = OnceLock::new();
    let tty = *IS_TTY.get_or_init(|| std::io::stderr().is_terminal());
    tty && !env_disables_color()
}

fn paint_with(enabled: bool, prefix: &str, value: &str) -> String {
    if enabled {
        format!("{prefix}{value}{RESET}")
    } else {
        value.to_string()
    }
}

fn paint(prefix: &str, value: &str) -> String {
    paint_with(colors_enabled(), prefix, value)
}

fn paint_stderr(prefix: &str, value: &str) -> String {
    paint_with(stderr_colors_enabled(), prefix, value)
}

/// Structural emphasis: the near-white end of the ramp.
pub fn bold(value: &str) -> String {
    paint(STRONG, value)
}

/// Body text: one step below `bold`, still clearly readable.
pub fn text(value: &str) -> String {
    paint(FOREGROUND, value)
}

/// Labels, table headers and secondary detail.
pub fn dim(value: &str) -> String {
    paint(MUTED, value)
}

/// Rules, placeholders and the quietest interface marks.
pub fn faint(value: &str) -> String {
    paint(FAINT, value)
}

/// Success is one of the two deliberate colour exceptions.
pub fn green(value: &str) -> String {
    paint(SUCCESS, value)
}

/// Failure is the other deliberate colour exception.
pub fn red(value: &str) -> String {
    paint(ERROR, value)
}

/// Terminal width in columns, defaulting to 80 like v1.
pub fn terminal_width() -> usize {
    terminal_size::terminal_size()
        .map(|(width, _)| width.0 as usize)
        .filter(|width| *width > 0)
        .map(|width| width.max(8))
        .unwrap_or(80)
}

/// Display width of a single char: 0 for combining/joiner marks, 2 for wide
/// East Asian and emoji code points, 1 otherwise.
fn char_width(ch: char) -> usize {
    let code = ch as u32;
    // Fast path: printable ASCII and Latin-1 are always one column and are by
    // far the most common characters in tables, ids and labels.
    if code < 0x0300 {
        return 1;
    }
    if matches!(code, 0x200d | 0xfe0e | 0xfe0f) || (0x0300..=0x036f).contains(&code) {
        return 0;
    }
    if (0x1100..=0x11ff).contains(&code)
        || (0x2e80..=0xa4cf).contains(&code)
        || (0xac00..=0xd7af).contains(&code)
        || (0xf900..=0xfaff).contains(&code)
        || (0xfe10..=0xfe6f).contains(&code)
        || (0xff00..=0xff60).contains(&code)
        || (0xffe0..=0xffe6).contains(&code)
        || (0x1f000..=0x1faff).contains(&code)
        || (0x20000..=0x3ffff).contains(&code)
    {
        return 2;
    }
    1
}

/// Display width of `value`, skipping ANSI escapes without allocating.
pub fn visible_len(value: &str) -> usize {
    if !value.as_bytes().contains(&0x1b) {
        return value.chars().map(char_width).sum();
    }
    let mut width = 0;
    let mut chars = value.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\x1b' && chars.peek() == Some(&'[') {
            chars.next();
            for next in chars.by_ref() {
                if ('@'..='~').contains(&next) {
                    break;
                }
            }
            continue;
        }
        width += char_width(ch);
    }
    width
}

pub fn pad_display(value: &str, width: usize) -> String {
    let mut out = value.to_string();
    let padding = width.saturating_sub(visible_len(value));
    out.push_str(&" ".repeat(padding));
    out
}

pub fn truncate(value: &str, width: usize) -> String {
    if width == 0 {
        return String::new();
    }
    if visible_len(value) <= width {
        return value.to_string();
    }
    if width == 1 {
        return "…".to_string();
    }
    let mut out = String::new();
    let mut used = 0;
    for ch in value.chars() {
        let size = char_width(ch);
        if used + size > width - 1 {
            break;
        }
        out.push(ch);
        used += size;
    }
    out.push('…');
    out
}

fn split_long_word(word: &str, width: usize) -> Vec<String> {
    let mut parts = Vec::new();
    let mut line = String::new();
    let mut used = 0;
    for ch in word.chars() {
        let size = char_width(ch);
        if !line.is_empty() && used + size > width {
            parts.push(std::mem::take(&mut line));
            used = 0;
        }
        line.push(ch);
        used += size;
    }
    if !line.is_empty() {
        parts.push(line);
    }
    if parts.is_empty() {
        parts.push(String::new());
    }
    parts
}

/// Word-wrap `value` to `width` display columns, preserving blank lines.
pub fn wrap_text(value: &str, width: usize) -> Vec<String> {
    if width < 1 {
        return vec![String::new()];
    }
    let mut lines = Vec::new();

    for paragraph in value.split('\n') {
        let paragraph = paragraph.trim_end_matches('\r');
        let mut line = String::new();
        let mut line_width = 0usize;

        for word in paragraph.split_whitespace() {
            let word_width = visible_len(word);
            if word_width > width {
                if !line.is_empty() {
                    lines.push(std::mem::take(&mut line));
                }
                let mut pieces = split_long_word(word, width);
                let last = pieces.pop().unwrap_or_default();
                lines.extend(pieces);
                line_width = visible_len(&last);
                line = last;
            } else if line.is_empty() {
                line = word.to_string();
                line_width = word_width;
            } else if line_width + 1 + word_width <= width {
                line.push(' ');
                line.push_str(word);
                line_width += 1 + word_width;
            } else {
                lines.push(std::mem::take(&mut line));
                line = word.to_string();
                line_width = word_width;
            }
        }

        if !line.is_empty() {
            lines.push(line);
        } else if paragraph.is_empty() {
            lines.push(String::new());
        }
    }

    if lines.is_empty() {
        lines.push(String::new());
    }
    lines
}

/* ── Status lines ───────────────────────── */

pub fn success(message: &str) {
    if is_quiet() {
        return;
    }
    let safe = crate::util::sanitize_terminal_text(message, true);
    if is_screen_reader() {
        println!("OK: {safe}");
    } else {
        println!("\n{} {}\n", green(glyph("✓", "[ok]")), text(&safe));
    }
}

pub fn failure(message: &str) {
    let safe = crate::util::sanitize_terminal_text(message, true);
    if is_screen_reader() {
        eprintln!("ERROR: {safe}");
    } else {
        eprintln!("\n{} {}\n", paint_stderr(ERROR, glyph("✗", "[err]")), safe);
    }
}

/// Render a structured, human-friendly error on stderr (or JSON when
/// `AIDC_ERROR_FORMAT=json`), always preserving the underlying error message.
pub fn failure_detailed(err: &crate::error::AidError) {
    let details = err.details();
    let json_err = std::env::var("AIDC_ERROR_FORMAT")
        .map(|v| v.trim().eq_ignore_ascii_case("json"))
        .unwrap_or(false);
    if json_err {
        if let Ok(rendered) = serde_json::to_string_pretty(&details.to_json()) {
            eprintln!("{rendered}");
            return;
        }
    }

    let safe_msg = crate::util::sanitize_terminal_text(&details.message, true);
    if is_screen_reader() {
        eprintln!("ERROR ({}): {}", details.code, safe_msg);
        if let Some(suggestion) = &details.suggestion {
            eprintln!("Suggested fix: {suggestion}");
        }
        if let Some(hint) = &details.hint_command {
            eprintln!("Diagnostics: {hint}");
        }
        return;
    }

    eprintln!(
        "\n{} {}",
        paint_stderr(ERROR, glyph("✗", "[err]")),
        safe_msg
    );
    if !is_quiet() && details.code != "CLI_USAGE" {
        if let Some(suggestion) = &details.suggestion {
            let safe_sug = crate::util::sanitize_terminal_text(suggestion, true);
            eprintln!("  {} {safe_sug}", paint_stderr(MUTED, "Suggested fix:"));
        }
        let sep = glyph("·", "|");
        let mut meta = format!("Error: {}", details.code);
        if let Some(hint) = &details.hint_command {
            meta.push_str(&format!(" {sep} Run `{hint}` for diagnostics"));
        }
        if is_verbose() {
            meta.push_str(&format!(" {sep} {}", details.doc_url));
        }
        eprintln!("  {}", paint_stderr(FAINT, &meta));
    }
    eprintln!();
}

/// Warnings stay monochrome: a bold mark, not a third accent colour.
pub fn warn(message: &str) {
    let safe = crate::util::sanitize_terminal_text(message, true);
    if is_screen_reader() {
        eprintln!("WARN: {safe}");
    } else {
        eprintln!(
            "{} {}",
            paint_stderr(STRONG, glyph("!", "[warn]")),
            paint_stderr(FOREGROUND, &safe)
        );
    }
}

pub fn info_line(message: &str) {
    if is_quiet() {
        return;
    }
    let safe = crate::util::sanitize_terminal_text(message, true);
    if is_screen_reader() {
        println!("INFO: {safe}");
    } else {
        println!("  {} {}", dim(glyph("ℹ", "[i]")), text(&safe));
    }
}

pub fn detail(message: &str) {
    if !is_verbose() || is_quiet() || is_json_mode() {
        return;
    }
    let safe = crate::util::sanitize_terminal_text(message, true);
    if is_screen_reader() {
        println!("DETAIL: {safe}");
    } else {
        println!("  {}", faint(&safe));
    }
}

pub fn step_banner(current: usize, total: usize, title: &str) {
    if is_quiet() {
        return;
    }
    let safe = crate::util::sanitize_terminal_text(title, true);
    if is_screen_reader() {
        println!("Step {current} of {total}: {safe}");
    } else {
        println!(
            "\n  {} {}",
            dim(&format!("Step {current}/{total}")),
            bold(&safe)
        );
    }
}

pub fn info(message: &str) {
    if is_quiet() {
        return;
    }
    let safe = crate::util::sanitize_terminal_text(message, true);
    if is_screen_reader() {
        println!("{safe}");
        return;
    }
    let width = terminal_width();
    for line in wrap_text(&safe, width.saturating_sub(2)) {
        println!("  {}", text(&line));
    }
}

/* ── Headings ───────────────────────────── */

pub fn heading(text: &str) {
    if is_quiet() {
        return;
    }
    if is_screen_reader() {
        println!("\n{}", text.to_uppercase());
    } else {
        println!("\n{}\n", dim(&text.to_uppercase()));
    }
}

/* ── Key / value block ──────────────────── */

pub fn fields(rows: &[(&str, Option<String>)]) {
    let visible: Vec<(&str, String)> = rows
        .iter()
        .filter_map(|(label, value)| {
            value
                .as_deref()
                .map(|value| (*label, crate::util::sanitize_terminal_text(value, true)))
        })
        .collect();
    if visible.is_empty() {
        return;
    }

    let width = terminal_width();
    let max_label = visible
        .iter()
        .map(|(label, _)| visible_len(label))
        .max()
        .unwrap_or(0);
    let label_width = 24.min(1.max(max_label.min(width / 3)));
    let value_width = 1.max(width.saturating_sub(label_width + 6));

    println!();
    for (label, value) in &visible {
        let value = value.as_str();
        let label_size = visible_len(label);
        if label_size > label_width {
            for line in wrap_text(label, label_width) {
                println!("  {}", dim(&line));
            }
            for line in wrap_text(value, 1.max(width.saturating_sub(4))) {
                println!("    {}", bold(&line));
            }
            continue;
        }

        if visible_len(value) <= value_width && !value.contains('\n') {
            println!(
                "  {}  {}",
                dim(&pad_display(label, label_width)),
                bold(value)
            );
            continue;
        }

        println!("  {}", dim(label));
        for line in wrap_text(value, value_width) {
            println!("    {}", bold(&line));
        }
    }
    println!();
}

/* ── Responsive table ───────────────────── */

fn allocate_column_widths(natural: &[usize], headers: &[&str], available: usize) -> Vec<usize> {
    let mut widths: Vec<usize> = natural
        .iter()
        .enumerate()
        .map(|(index, natural)| (*natural).min(6.max(18.min(visible_len(headers[index])))))
        .collect();
    let mut remaining = available as isize - widths.iter().sum::<usize>() as isize;

    while remaining > 0 {
        let mut target: Option<usize> = None;
        let mut largest_ratio = 0f64;
        for index in 0..widths.len() {
            if widths[index] >= natural[index] {
                continue;
            }
            let ratio = natural[index] as f64 / 1f64.max(widths[index] as f64);
            if ratio > largest_ratio {
                target = Some(index);
                largest_ratio = ratio;
            }
        }
        match target {
            Some(index) => {
                widths[index] += 1;
                remaining -= 1;
            }
            None => break,
        }
    }

    widths
}

fn render_wide_table(headers: &[&str], rows: &[Vec<String>], natural: &[usize], width: usize) {
    let gap = "  ";
    let available = 1.max(width.saturating_sub(3 + gap.len() * (headers.len().saturating_sub(1))));
    let widths = if natural.iter().sum::<usize>() <= available {
        natural.to_vec()
    } else {
        allocate_column_widths(natural, headers, available)
    };

    let header_lines: Vec<Vec<String>> = headers
        .iter()
        .enumerate()
        .map(|(index, header)| wrap_text(header, widths[index]))
        .collect();
    let header_height = header_lines.iter().map(Vec::len).max().unwrap_or(1);
    for line in 0..header_height {
        let cells: Vec<String> = header_lines
            .iter()
            .enumerate()
            .map(|(index, lines)| {
                dim(&pad_display(
                    lines.get(line).map(String::as_str).unwrap_or(""),
                    widths[index],
                ))
            })
            .collect();
        println!("  {}", cells.join(gap));
    }
    let rule_ch = glyph("─", "-");
    let rule_gap = glyph("──", "--");
    let rule: Vec<String> = widths
        .iter()
        .map(|size| faint(&rule_ch.repeat(*size)))
        .collect();
    if !is_screen_reader() {
        println!("  {}", rule.join(&faint(rule_gap)));
    }

    for row in rows {
        let cells: Vec<Vec<String>> = row
            .iter()
            .enumerate()
            .map(|(index, value)| wrap_text(value, widths[index]))
            .collect();
        let height = cells.iter().map(Vec::len).max().unwrap_or(1);
        for line in 0..height {
            let rendered: Vec<String> = cells
                .iter()
                .enumerate()
                .map(|(index, lines)| {
                    text(&pad_display(
                        lines.get(line).map(String::as_str).unwrap_or(""),
                        widths[index],
                    ))
                })
                .collect();
            println!("  {}", rendered.join(gap));
        }
    }
}

/// Render a table, falling back to a stacked layout on narrow terminals.
pub fn table(headers: &[&str], rows: &[Vec<String>]) {
    if headers.is_empty() {
        return;
    }
    if rows.is_empty() {
        println!("\n{}\n", faint("(empty)"));
        return;
    }

    let sanitized_rows: Vec<Vec<String>> = rows
        .iter()
        .map(|row| {
            row.iter()
                .map(|cell| crate::util::sanitize_terminal_text(cell, true))
                .collect()
        })
        .collect();
    let rows = &sanitized_rows;

    let natural: Vec<usize> = headers
        .iter()
        .enumerate()
        .map(|(index, header)| {
            rows.iter()
                .map(|row| visible_len(row.get(index).map(String::as_str).unwrap_or("")))
                .max()
                .unwrap_or(0)
                .max(visible_len(header))
        })
        .collect();
    let width = terminal_width();
    let minimum_table_width = 2 + headers.len() * 6 + headers.len().saturating_sub(1) * 2;

    println!();
    if width >= 72 && width >= minimum_table_width {
        render_wide_table(headers, rows, &natural, width);
    } else {
        let primary_width = 1.max(width.saturating_sub(4));
        for row in rows {
            let primary = row.first().cloned().unwrap_or_default();
            for title in wrap_text(&primary, primary_width) {
                println!("  {}", bold(&title));
            }
            for (index, header) in headers.iter().enumerate().skip(1) {
                let label = format!("{header}:");
                for label_line in wrap_text(&label, 1.max(width.saturating_sub(4))) {
                    println!("    {}", dim(&label_line));
                }
                let value = row.get(index).cloned().unwrap_or_default();
                for line in wrap_text(&value, 1.max(width.saturating_sub(6))) {
                    println!("      {}", text(&line));
                }
            }
            println!();
        }
    }
    println!();
}

/* ── Usage ──────────────────────────────── */

pub fn usage(body: &str) {
    println!();
    for line in body.trim().split('\n') {
        for wrapped in wrap_text(line, 1.max(terminal_width().saturating_sub(2))) {
            println!("  {}", text(&wrapped));
        }
    }
    println!();
}

/* ── Responsive command list ───────────── */

pub fn command_list(rows: &[(&str, &str)]) {
    if rows.is_empty() {
        return;
    }

    let width = terminal_width();
    let indent = "    ";
    let gap = "  ";
    let command_width = rows
        .iter()
        .map(|(command, _)| visible_len(command))
        .max()
        .unwrap_or(0);
    let align_columns = width >= 72
        && command_width <= 30
        && width.saturating_sub(indent.len() + command_width + gap.len()) >= 24;

    println!();

    for (command, description) in rows {
        if align_columns {
            let description_width =
                1.max(width.saturating_sub(indent.len() + command_width + gap.len() + 1));
            let description_lines = wrap_text(description, description_width);
            println!(
                "{indent}{}{gap}{}",
                bold(&pad_display(command, command_width)),
                text(description_lines.first().map(String::as_str).unwrap_or(""))
            );
            let continuation = format!("{indent}{}{gap}", " ".repeat(command_width));
            for line in description_lines.iter().skip(1) {
                println!("{continuation}{}", text(line));
            }
            continue;
        }

        if visible_len(&format!("{indent}{command}{gap}{description}")) <= width {
            println!("{indent}{}{gap}{}", bold(command), text(description));
            continue;
        }

        let safe_command = truncate(command, 1.max(width.saturating_sub(indent.len())));
        println!("{indent}{}", bold(&safe_command));
        let description_indent = format!("{indent}  ");
        for line in wrap_text(
            description,
            1.max(width.saturating_sub(description_indent.len())),
        ) {
            println!("{description_indent}{}", text(&line));
        }
    }
    println!();
}

/* ── Machine-readable output ───────────── */

pub fn json_output(value: &serde_json::Value) {
    match serde_json::to_string_pretty(value) {
        Ok(text) => println!("{text}"),
        Err(_) => println!("null"),
    }
}

/* ── Banner ─────────────────────────────── */

/// Half-block wordmark, falling back to plain ASCII in `--ascii` or
/// `--screen-reader` mode.
pub fn show_banner(version: &str) {
    if is_quiet() {
        return;
    }
    let stdout = std::io::stdout();
    let mut handle = stdout.lock();
    if is_screen_reader() {
        let _ = writeln!(handle, "Ace ID CLI v{version}\n");
        let _ = handle.flush();
        return;
    }
    let _ = writeln!(handle);
    if use_ascii() {
        let _ = writeln!(
            handle,
            "   {}  {}",
            bold("AIDC CLI"),
            faint(&format!("v{version}"))
        );
        let _ = writeln!(handle);
        let _ = handle.flush();
        return;
    }
    const WORDMARK: [&str; 2] = ["   ▄▀█ █ █▀▄ █▀▀", "   █▀█ █ █▄▀ █▄▄"];
    for line in WORDMARK {
        let _ = writeln!(handle, "{}", bold(line));
    }
    let _ = writeln!(
        handle,
        "   {}  {}",
        dim("CLI"),
        faint(&format!("v{version}"))
    );
    let _ = writeln!(handle);
    let _ = handle.flush();
}

/* ── Screen helpers ─────────────────────── */

/// Clear the visible screen on the normal buffer (scrollback is preserved).
pub fn clear_screen() {
    if !std::io::stdout().is_terminal()
        || is_screen_reader()
        || is_quiet()
        || is_json_mode()
        || env_disables_color()
    {
        return;
    }
    let mut handle = std::io::stdout();
    let _ = write!(handle, "\x1b[H\x1b[2J");
    let _ = handle.flush();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn visible_len_ignores_ansi_sequences() {
        assert_eq!(visible_len("\x1b[1mabc\x1b[0m"), 3);
        assert_eq!(visible_len("abc"), 3);
    }

    #[test]
    fn wide_characters_count_as_two_columns() {
        assert_eq!(visible_len("日本"), 4);
    }

    #[test]
    fn wrap_breaks_on_word_boundaries() {
        assert_eq!(
            wrap_text("the quick brown fox", 9),
            vec!["the quick", "brown fox"]
        );
    }

    #[test]
    fn wrap_splits_words_longer_than_the_width() {
        assert_eq!(wrap_text("abcdefghij", 4), vec!["abcd", "efgh", "ij"]);
    }

    #[test]
    fn wrap_preserves_blank_lines() {
        assert_eq!(wrap_text("a\n\nb", 10), vec!["a", "", "b"]);
    }

    #[test]
    fn truncate_appends_ellipsis() {
        assert_eq!(truncate("abcdef", 4), "abc…");
        assert_eq!(truncate("abc", 4), "abc");
        assert_eq!(truncate("abc", 1), "…");
    }

    #[test]
    fn pad_display_uses_visible_width() {
        assert_eq!(pad_display("ab", 4), "ab  ");
        assert_eq!(visible_len(&pad_display("日本", 4)), 4);
    }

    #[test]
    fn colour_off_returns_plain_text() {
        for prefix in [STRONG, FOREGROUND, MUTED, FAINT, SUCCESS, ERROR] {
            assert_eq!(paint_with(false, prefix, "value"), "value");
        }
    }

    /// Extract the truecolor channels from a style prefix.
    fn channels(prefix: &str) -> (u8, u8, u8) {
        let body = prefix.strip_prefix("\x1b[38;2;").expect("truecolor prefix");
        let end = body.find('m').expect("terminated prefix");
        let mut parts = body[..end]
            .split(';')
            .map(|part| part.parse::<u8>().expect("channel"));
        (
            parts.next().expect("red"),
            parts.next().expect("green"),
            parts.next().expect("blue"),
        )
    }

    #[test]
    fn the_ramp_is_truly_monochrome() {
        for prefix in [STRONG, FOREGROUND, MUTED, FAINT] {
            let (red, green, blue) = channels(prefix);
            assert!(red == green && green == blue, "{prefix} carries a hue");
        }
    }

    #[test]
    fn success_and_error_are_the_only_accents() {
        let success = channels(SUCCESS);
        let error = channels(ERROR);
        for accent in [success, error] {
            let (red, green, blue) = accent;
            assert!(red != green || green != blue, "accent {accent:?} is grey");
        }
        assert_ne!(success, error);
        for prefix in [STRONG, FOREGROUND, MUTED, FAINT] {
            let ramp = channels(prefix);
            assert_ne!(ramp, success);
            assert_ne!(ramp, error);
        }
    }
}
