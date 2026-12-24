//! Interactive prompts, arrow-key selection, and searchable menus.
//!
//! Uses zero external dependencies: raw mode is entered via `libc::tcsetattr`
//! on Unix and `kernel32` console mode on Windows, always restored on drop.
//! When screen-reader mode is active (or raw mode is unavailable), selections
//! cleanly fall back to numbered text prompts.

use std::io::{self, BufRead, IsTerminal, Read, Write};

use crate::error::{AidError, ErrorKind, Result};
use crate::terminal::output::{
    bold, dim, glyph, is_json_mode, is_no_interactive, is_screen_reader,
};

/// True when both stdin and stdout are terminals and interactivity has not been
/// disabled via `--no-interactive`, `--json`, or `AIDC_NO_INTERACTIVE`.
pub fn is_interactive() -> bool {
    !is_no_interactive()
        && !is_json_mode()
        && std::io::stdin().is_terminal()
        && std::io::stdout().is_terminal()
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SelectOption {
    pub label: String,
    pub description: Option<String>,
}

impl SelectOption {
    pub fn new(label: impl Into<String>, description: impl Into<String>) -> Self {
        let desc = description.into();
        Self {
            label: label.into(),
            description: if desc.is_empty() { None } else { Some(desc) },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StepInput<T> {
    Value(T),
    Back,
    Cancel,
}

fn read_line() -> Result<String> {
    let mut line = String::new();
    let read = io::stdin()
        .lock()
        .read_line(&mut line)
        .map_err(|err| AidError::new(format!("Could not read terminal input: {err}")))?;
    if read == 0 {
        return Err(AidError::new(
            "No input received from the terminal. Run this command interactively.",
        ));
    }
    Ok(line.trim().to_string())
}

/// Prompt with a default value shown in brackets. An empty answer keeps it.
pub fn prompt(label: &str, fallback: &str) -> Result<String> {
    print!("  {label} [{fallback}]: ");
    io::stdout().flush().ok();
    let answer = read_line()?;
    if answer.is_empty() {
        Ok(fallback.to_string())
    } else {
        Ok(answer)
    }
}

/// Prompt with optional `:back` and `:cancel` navigation keywords for wizards.
pub fn prompt_step(label: &str, fallback: &str, allow_back: bool) -> Result<StepInput<String>> {
    let hint = if allow_back {
        "Enter=keep, :back, :cancel"
    } else {
        "Enter=keep, :cancel"
    };
    if is_screen_reader() {
        print!("{label} (default: {fallback}; {hint}): ");
    } else {
        print!(
            "  {label} [{}] {}: ",
            bold(fallback),
            dim(&format!("({hint})"))
        );
    }
    io::stdout().flush().ok();
    let answer = read_line()?;
    match answer.to_ascii_lowercase().as_str() {
        ":back" | "back" if allow_back => Ok(StepInput::Back),
        ":cancel" | ":quit" | "cancel" => Ok(StepInput::Cancel),
        "" => Ok(StepInput::Value(fallback.to_string())),
        _ => Ok(StepInput::Value(answer)),
    }
}

/// Ask a yes/no question; anything other than `y`/`yes` is treated as no.
pub fn confirm(message: &str) -> Result<bool> {
    print!("{message}");
    io::stdout().flush().ok();
    let answer = read_line()?;
    Ok(matches!(answer.to_lowercase().as_str(), "y" | "yes"))
}

/// Present a selection list. Returns `Ok(None)` when cancelled (Esc / `q`).
pub fn select(
    title: &str,
    options: &[SelectOption],
    default_index: usize,
    searchable: bool,
) -> Result<Option<usize>> {
    if options.is_empty() {
        return Ok(None);
    }
    if !is_interactive() {
        return Err(AidError::with_kind(
            ErrorKind::Cancelled,
            "Interactive selection requires a terminal (or remove --no-interactive).",
        ));
    }
    let start = default_index.min(options.len() - 1);
    if !is_screen_reader() {
        if let Some(guard) = RawModeGuard::enter() {
            let result = select_raw(title, options, start, searchable);
            drop(guard);
            return result;
        }
    }
    select_numbered(title, options, start)
}

fn select_numbered(
    title: &str,
    options: &[SelectOption],
    default_index: usize,
) -> Result<Option<usize>> {
    println!("\n  {title}");
    for (idx, opt) in options.iter().enumerate() {
        let marker = if idx == default_index {
            " (default)"
        } else {
            ""
        };
        match &opt.description {
            Some(desc) => println!("  {}) {} - {}{marker}", idx + 1, opt.label, desc),
            None => println!("  {}) {}{marker}", idx + 1, opt.label),
        }
    }
    loop {
        print!(
            "  Choose [1-{}] or q to cancel (default {}): ",
            options.len(),
            default_index + 1
        );
        io::stdout().flush().ok();
        let raw = read_line()?;
        if raw.is_empty() {
            return Ok(Some(default_index));
        }
        if matches!(raw.to_ascii_lowercase().as_str(), "q" | "quit" | "cancel") {
            return Ok(None);
        }
        if let Ok(num) = raw.parse::<usize>() {
            if (1..=options.len()).contains(&num) {
                return Ok(Some(num - 1));
            }
        }
        println!("  Please enter a number between 1 and {}.", options.len());
    }
}

fn filter_indices(options: &[SelectOption], query: &str) -> Vec<usize> {
    let q = query.trim().to_ascii_lowercase();
    if q.is_empty() {
        return (0..options.len()).collect();
    }
    options
        .iter()
        .enumerate()
        .filter(|(_, opt)| {
            opt.label.to_ascii_lowercase().contains(&q)
                || opt
                    .description
                    .as_deref()
                    .is_some_and(|d| d.to_ascii_lowercase().contains(&q))
        })
        .map(|(idx, _)| idx)
        .collect()
}

fn select_raw(
    title: &str,
    options: &[SelectOption],
    default_index: usize,
    searchable: bool,
) -> Result<Option<usize>> {
    let mut query = String::new();
    let mut cursor = default_index;
    let mut drawn_lines = 0usize;
    let pointer = glyph("❯", ">");
    let max_visible = 12usize;

    loop {
        let filtered = filter_indices(options, &query);
        if filtered.is_empty() {
            cursor = 0;
        } else if cursor >= filtered.len() {
            cursor = filtered.len() - 1;
        }

        let mut out = io::stdout();
        if drawn_lines > 0 {
            let _ = write!(out, "\r\x1b[{drawn_lines}A\x1b[J");
        }
        let mut lines = 0usize;
        let help = if searchable {
            "↑/↓ move, type to filter, Enter select, Esc cancel"
        } else {
            "↑/↓ move, Enter select, Esc cancel"
        };
        let _ = writeln!(out, "  {}  {}", bold(title), dim(&format!("({help})")));
        lines += 1;
        if searchable {
            let _ = writeln!(out, "  {} {}", dim("Filter:"), query);
            lines += 1;
        }
        if filtered.is_empty() {
            let _ = writeln!(out, "    {}", dim("(no matching entries)"));
            lines += 1;
        } else {
            let window_start = cursor.saturating_sub(max_visible / 2);
            let window_end = (window_start + max_visible).min(filtered.len());
            for (pos, &orig_idx) in filtered[window_start..window_end].iter().enumerate() {
                let actual = window_start + pos;
                let opt = &options[orig_idx];
                let mark = if actual == cursor { pointer } else { " " };
                let label = if actual == cursor {
                    bold(&opt.label)
                } else {
                    opt.label.clone()
                };
                match &opt.description {
                    Some(desc) => {
                        let _ = writeln!(out, "  {mark} {label}  {}", dim(desc));
                    }
                    None => {
                        let _ = writeln!(out, "  {mark} {label}");
                    }
                }
                lines += 1;
            }
        }
        let _ = out.flush();
        drawn_lines = lines;

        match read_key().unwrap_or(Key::Esc) {
            Key::Up => {
                if !filtered.is_empty() {
                    cursor = if cursor == 0 {
                        filtered.len() - 1
                    } else {
                        cursor - 1
                    };
                }
            }
            Key::Down => {
                if !filtered.is_empty() {
                    cursor = (cursor + 1) % filtered.len();
                }
            }
            Key::Char('k') if !searchable => {
                if !filtered.is_empty() {
                    cursor = if cursor == 0 {
                        filtered.len() - 1
                    } else {
                        cursor - 1
                    };
                }
            }
            Key::Char('j') if !searchable => {
                if !filtered.is_empty() {
                    cursor = (cursor + 1) % filtered.len();
                }
            }
            Key::Char('q') if !searchable => return Ok(None),
            Key::Enter => {
                if let Some(&orig) = filtered.get(cursor) {
                    return Ok(Some(orig));
                }
            }
            Key::Backspace if searchable => {
                query.pop();
                cursor = 0;
            }
            Key::Char(ch) if searchable && !ch.is_control() => {
                query.push(ch);
                cursor = 0;
            }
            Key::Esc | Key::CtrlC => return Ok(None),
            _ => {}
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Key {
    Up,
    Down,
    Enter,
    Esc,
    Backspace,
    CtrlC,
    Char(char),
    Other,
}

fn read_key() -> io::Result<Key> {
    let mut stdin = io::stdin();
    let mut buf = [0u8; 1];
    if stdin.read(&mut buf)? == 0 {
        return Ok(Key::Esc);
    }
    match buf[0] {
        3 => Ok(Key::CtrlC),
        b'\r' | b'\n' => Ok(Key::Enter),
        8 | 127 => Ok(Key::Backspace),
        27 => {
            if stdin_has_pending_byte(40) {
                let mut seq = [0u8; 2];
                if stdin.read(&mut seq[..1])? == 1
                    && matches!(seq[0], b'[' | b'O')
                    && stdin_has_pending_byte(40)
                    && stdin.read(&mut seq[1..2])? == 1
                {
                    return match seq[1] {
                        b'A' => Ok(Key::Up),
                        b'B' => Ok(Key::Down),
                        _ => Ok(Key::Other),
                    };
                }
            }
            Ok(Key::Esc)
        }
        byte if byte.is_ascii() => Ok(Key::Char(byte as char)),
        _ => Ok(Key::Other),
    }
}

fn stdin_has_pending_byte(timeout_ms: i32) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::io::AsRawFd;
        let mut pfd = libc::pollfd {
            fd: io::stdin().as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        let rc = unsafe { libc::poll(&mut pfd, 1, timeout_ms) };
        rc > 0 && (pfd.revents & libc::POLLIN) != 0
    }
    #[cfg(windows)]
    {
        #[link(name = "kernel32")]
        extern "system" {
            fn GetStdHandle(id: u32) -> *mut std::ffi::c_void;
            fn WaitForSingleObject(handle: *mut std::ffi::c_void, ms: u32) -> u32;
        }
        const STD_INPUT_HANDLE: u32 = 0xFFFF_FFF6;
        const WAIT_OBJECT_0: u32 = 0;
        let handle = unsafe { GetStdHandle(STD_INPUT_HANDLE) };
        if handle.is_null() || handle as isize == -1 {
            return false;
        }
        let ms = timeout_ms.max(0) as u32;
        unsafe { WaitForSingleObject(handle, ms) == WAIT_OBJECT_0 }
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = timeout_ms;
        false
    }
}

struct RawModeGuard {
    #[cfg(unix)]
    original: libc::termios,
    #[cfg(windows)]
    handle: *mut std::ffi::c_void,
    #[cfg(windows)]
    original_mode: u32,
}

impl RawModeGuard {
    #[cfg(unix)]
    fn enter() -> Option<Self> {
        use std::os::unix::io::AsRawFd;
        let fd = io::stdin().as_raw_fd();
        let mut original = std::mem::MaybeUninit::<libc::termios>::uninit();
        let rc = unsafe { libc::tcgetattr(fd, original.as_mut_ptr()) };
        if rc != 0 {
            return None;
        }
        let original = unsafe { original.assume_init() };
        let mut raw = original;
        raw.c_lflag &= !(libc::ICANON | libc::ECHO);
        raw.c_cc[libc::VMIN] = 1;
        raw.c_cc[libc::VTIME] = 0;
        let rc = unsafe { libc::tcsetattr(fd, libc::TCSANOW, &raw) };
        if rc != 0 {
            return None;
        }
        Some(Self { original })
    }

    #[cfg(windows)]
    fn enter() -> Option<Self> {
        #[link(name = "kernel32")]
        extern "system" {
            fn GetStdHandle(id: u32) -> *mut std::ffi::c_void;
            fn GetConsoleMode(handle: *mut std::ffi::c_void, mode: *mut u32) -> i32;
            fn SetConsoleMode(handle: *mut std::ffi::c_void, mode: u32) -> i32;
        }
        const STD_INPUT_HANDLE: u32 = 0xFFFF_FFF6;
        const ENABLE_LINE_INPUT: u32 = 0x0002;
        const ENABLE_ECHO_INPUT: u32 = 0x0004;
        const ENABLE_VIRTUAL_TERMINAL_INPUT: u32 = 0x0200;
        let handle = unsafe { GetStdHandle(STD_INPUT_HANDLE) };
        if handle.is_null() || handle as isize == -1 {
            return None;
        }
        let mut original_mode = 0u32;
        if unsafe { GetConsoleMode(handle, &mut original_mode) } == 0 {
            return None;
        }
        let next = (original_mode & !(ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT))
            | ENABLE_VIRTUAL_TERMINAL_INPUT;
        if unsafe { SetConsoleMode(handle, next) } == 0 {
            return None;
        }
        Some(Self {
            handle,
            original_mode,
        })
    }

    #[cfg(not(any(unix, windows)))]
    fn enter() -> Option<Self> {
        None
    }
}

impl Drop for RawModeGuard {
    fn drop(&mut self) {
        #[cfg(unix)]
        {
            use std::os::unix::io::AsRawFd;
            let fd = io::stdin().as_raw_fd();
            unsafe {
                libc::tcsetattr(fd, libc::TCSANOW, &self.original);
            }
        }
        #[cfg(windows)]
        {
            #[link(name = "kernel32")]
            extern "system" {
                fn SetConsoleMode(handle: *mut std::ffi::c_void, mode: u32) -> i32;
            }
            unsafe {
                SetConsoleMode(self.handle, self.original_mode);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn non_tty_is_not_interactive() {
        assert!(!is_interactive());
    }

    #[test]
    fn filter_matches_labels_and_descriptions() {
        let opts = vec![
            SelectOption::new("doctor", "Check CLI health"),
            SelectOption::new("login", "Authenticate"),
        ];
        assert_eq!(filter_indices(&opts, ""), vec![0, 1]);
        assert_eq!(filter_indices(&opts, "health"), vec![0]);
        assert_eq!(filter_indices(&opts, "LOG"), vec![1]);
        assert!(filter_indices(&opts, "zzz").is_empty());
    }
}
