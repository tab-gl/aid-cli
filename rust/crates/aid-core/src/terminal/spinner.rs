//! Lightweight progress spinner and honest byte-count progress bar.
//!
//! All live animations write exclusively to `stderr` and are automatically
//! disabled when `stderr` is not a terminal, or when `NO_COLOR`, `TERM=dumb`,
//! `--quiet`, `--json`, or `--screen-reader` is active.

use std::io::{IsTerminal, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use crate::terminal::output::{
    env_disables_color, format_bytes, is_json_mode, is_quiet, is_screen_reader, use_ascii,
};

const UNICODE_FRAMES: [&str; 10] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];
const ASCII_FRAMES: [&str; 4] = ["-", "\\", "|", "/"];
const INTERVAL: Duration = Duration::from_millis(100);

fn live_stderr_enabled() -> bool {
    !env_disables_color()
        && !is_quiet()
        && !is_json_mode()
        && !is_screen_reader()
        && std::io::stderr().is_terminal()
}

pub struct Spinner {
    message: Arc<Mutex<String>>,
    stop: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
    enabled: bool,
}

impl Spinner {
    pub fn start(message: &str) -> Self {
        let enabled = live_stderr_enabled();
        let ascii = use_ascii();
        if !enabled && is_screen_reader() && !is_quiet() && !is_json_mode() {
            eprintln!("WORKING: {message}");
        }
        let message = Arc::new(Mutex::new(message.to_string()));
        let stop = Arc::new(AtomicBool::new(false));

        let handle = if enabled {
            let thread_message = Arc::clone(&message);
            let thread_stop = Arc::clone(&stop);
            Some(std::thread::spawn(move || {
                let frames: &[&str] = if ascii {
                    &ASCII_FRAMES
                } else {
                    &UNICODE_FRAMES
                };
                let mut index = 0;
                while !thread_stop.load(Ordering::Relaxed) {
                    let current = thread_message
                        .lock()
                        .map(|value| value.clone())
                        .unwrap_or_default();
                    let mut stderr = std::io::stderr();
                    let _ = write!(stderr, "\r  {} {}", frames[index % frames.len()], current);
                    let _ = stderr.flush();
                    index += 1;
                    std::thread::sleep(INTERVAL);
                }
            }))
        } else {
            None
        };

        Self {
            message,
            stop,
            handle,
            enabled,
        }
    }

    pub fn update(&self, message: &str) {
        if let Ok(mut current) = self.message.lock() {
            *current = message.to_string();
        }
    }

    /// Finish the spinner and print a success line (same shape as `success`).
    pub fn succeed(mut self, message: &str) {
        self.finish();
        crate::terminal::success(message);
    }

    /// Finish the spinner without printing; the caller reports the error once.
    pub fn fail(mut self) {
        self.finish();
    }

    fn finish(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
        if self.enabled {
            let mut stderr = std::io::stderr();
            let _ = write!(stderr, "\r\x1b[2K");
            let _ = stderr.flush();
        }
    }
}

impl Drop for Spinner {
    fn drop(&mut self) {
        self.finish();
    }
}

/// Honest progress bar that only shows percentages when the exact total is known.
pub struct ProgressBar {
    label: String,
    total: Option<u64>,
    enabled: bool,
    ascii: bool,
    last_draw: Instant,
}

impl ProgressBar {
    pub fn start(label: &str, total: Option<u64>) -> Self {
        let enabled = live_stderr_enabled();
        let total = total.filter(|t| *t > 0);
        if !enabled && is_screen_reader() && !is_quiet() && !is_json_mode() {
            match total {
                Some(t) => eprintln!("PROGRESS: {label} ({})", format_bytes(t)),
                None => eprintln!("PROGRESS: {label}"),
            }
        }
        let bar = Self {
            label: label.to_string(),
            total,
            enabled,
            ascii: use_ascii(),
            last_draw: Instant::now() - Duration::from_secs(1),
        };
        bar.render(0);
        bar
    }

    pub fn set_bytes(&mut self, downloaded: u64) {
        if !self.enabled {
            return;
        }
        if self.last_draw.elapsed() < Duration::from_millis(80)
            && self.total.is_none_or(|t| downloaded < t)
        {
            return;
        }
        self.last_draw = Instant::now();
        self.render(downloaded);
    }

    pub fn finish(self, summary: Option<&str>) {
        if self.enabled {
            let mut stderr = std::io::stderr();
            let _ = write!(stderr, "\r\x1b[2K");
            let _ = stderr.flush();
        }
        if let Some(msg) = summary {
            if !is_quiet() && !is_json_mode() {
                crate::terminal::info(msg);
            }
        }
    }

    fn render(&self, downloaded: u64) {
        if !self.enabled {
            return;
        }
        let line = format_progress_line(&self.label, downloaded, self.total, self.ascii);
        let mut stderr = std::io::stderr();
        let _ = write!(stderr, "\r\x1b[2K  {line}");
        let _ = stderr.flush();
    }
}

pub fn format_progress_line(label: &str, done: u64, total: Option<u64>, ascii: bool) -> String {
    match total.filter(|t| *t > 0) {
        Some(total) => {
            let clamped = done.min(total);
            let width = 20usize;
            let filled = ((clamped as u128 * width as u128) / total as u128) as usize;
            let pct = (clamped as u128 * 100) / total as u128;
            let fill_ch = if ascii { "#" } else { "█" };
            let empty_ch = if ascii { "-" } else { "░" };
            let bar = format!(
                "{}{}",
                fill_ch.repeat(filled),
                empty_ch.repeat(width - filled)
            );
            format!(
                "{label} [{bar}] {pct:>3}% ({} / {})",
                format_bytes(clamped),
                format_bytes(total)
            )
        }
        None => format!("{label} ({} transferred)", format_bytes(done)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spinner_is_a_no_op_without_a_terminal() {
        let spinner = Spinner::start("working");
        assert!(!spinner.enabled);
        spinner.update("still working");
        spinner.fail();
    }

    #[test]
    fn progress_never_fakes_percentages_without_total() {
        let unknown = format_progress_line("Downloading", 2048, None, true);
        assert!(!unknown.contains('%'));
        assert!(unknown.contains("2.0 KiB"));

        let known = format_progress_line("Downloading", 512, Some(1024), true);
        assert!(known.contains(" 50%"));
        assert!(known.contains("[##########----------]"));
    }
}
