//! Small dependency-free helpers shared across modules.

use std::time::{SystemTime, UNIX_EPOCH};

/// Milliseconds since the Unix epoch, matching JavaScript's `Date.now()`.
pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// UTC timestamp in the ISO-8601 form used by v1 (`Date#toISOString`).
pub fn now_iso8601() -> String {
    format_iso8601(now_ms())
}

/// Format epoch milliseconds as `YYYY-MM-DDTHH:MM:SS.mmmZ`.
pub fn format_iso8601(epoch_ms: i64) -> String {
    let (seconds, millis) = (epoch_ms.div_euclid(1000), epoch_ms.rem_euclid(1000));
    let days = seconds.div_euclid(86_400);
    let time_of_day = seconds.rem_euclid(86_400);
    let (year, month, day) = civil_from_days(days);
    let hour = time_of_day / 3_600;
    let minute = (time_of_day % 3_600) / 60;
    let second = time_of_day % 60;
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}.{millis:03}Z")
}

/// Howard Hinnant's `civil_from_days` algorithm (proleptic Gregorian).
fn civil_from_days(days_since_epoch: i64) -> (i64, u32, u32) {
    let z = days_since_epoch + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    (year, m as u32, d as u32)
}

fn encode_base64(input: &[u8], alphabet: &[u8; 64], pad: bool) -> String {
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = u32::from(chunk[0]);
        let b1 = u32::from(chunk.get(1).copied().unwrap_or(0));
        let b2 = u32::from(chunk.get(2).copied().unwrap_or(0));
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(alphabet[(triple >> 18) as usize & 0x3f] as char);
        out.push(alphabet[(triple >> 12) as usize & 0x3f] as char);
        if chunk.len() > 1 {
            out.push(alphabet[(triple >> 6) as usize & 0x3f] as char);
        } else if pad {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(alphabet[triple as usize & 0x3f] as char);
        } else if pad {
            out.push('=');
        }
    }
    out
}

/// Standard base64 encoding with `=` padding (RFC 4648 §4).
pub fn base64_encode(input: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    encode_base64(input, ALPHABET, true)
}

/// Base64url encoding without padding (RFC 4648 §5).
pub fn base64url(input: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    encode_base64(input, ALPHABET, false)
}

/// Percent-encode a string using the RFC 3986 unreserved set.
pub fn percent_encode_rfc3986(value: &str) -> String {
    use std::fmt::Write;

    let mut out = String::with_capacity(value.len());
    for byte in value.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(byte as char);
            }
            _ => {
                let _ = write!(out, "%{byte:02X}");
            }
        }
    }
    out
}

/// Strip ANSI escape sequences (CSI/OSC) and control characters from untrusted
/// text before printing it to a terminal.
pub fn sanitize_terminal_text(value: &str, preserve_newlines: bool) -> String {
    let mut out = String::with_capacity(value.len());
    let mut chars = value.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\x1b' {
            match chars.peek().copied() {
                Some('[') => {
                    chars.next();
                    for next in chars.by_ref() {
                        if ('@'..='~').contains(&next) {
                            break;
                        }
                    }
                }
                Some(']') => {
                    chars.next();
                    while let Some(next) = chars.next() {
                        if next == '\x07' {
                            break;
                        }
                        if next == '\x1b' && chars.peek() == Some(&'\\') {
                            chars.next();
                            break;
                        }
                    }
                }
                _ => {}
            }
            continue;
        }
        let code = ch as u32;
        if ch == '\n' {
            out.push(if preserve_newlines { '\n' } else { ' ' });
        } else if ch == '\r' || ch == '\t' {
            if !preserve_newlines || ch == '\t' {
                out.push(' ');
            }
        } else if code < 0x20 || code == 0x7f || (0x80..=0x9f).contains(&code) {
            continue;
        } else {
            out.push(ch);
        }
    }
    out
}

/// Hex encoding, used for SHA-256 digests.
pub fn hex(input: &[u8]) -> String {
    let mut out = String::with_capacity(input.len() * 2);
    for byte in input {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

/// Format milliseconds as the seconds value JavaScript prints (`ms / 1000`).
///
/// v1 interpolated `${REQUEST_TIMEOUT_MS / 1000}s`, which renders 15000 as `15`
/// and 300 as `0.3`; messages must stay identical.
pub fn js_seconds(ms: u64) -> String {
    let whole = ms / 1000;
    let fraction = ms % 1000;
    if fraction == 0 {
        return whole.to_string();
    }
    let mut text = format!("{whole}.{fraction:03}");
    while text.ends_with('0') {
        text.pop();
    }
    text
}

/// Check whether an executable named `name` (or an explicit path) is runnable.
pub fn command_exists(name: &str) -> bool {
    find_command(name).is_some()
}

/// Locate all matching executables named `name` on `PATH` (or check an explicit path).
pub fn find_commands(name: &str) -> Vec<std::path::PathBuf> {
    if name.is_empty() {
        return Vec::new();
    }
    let path = std::path::Path::new(name);
    if path.components().count() > 1 {
        return if is_executable_file(path) {
            vec![path.to_path_buf()]
        } else {
            Vec::new()
        };
    }
    let Some(path_var) = std::env::var_os("PATH") else {
        return Vec::new();
    };
    let mut found = Vec::new();
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(name);
        if is_executable_file(&candidate) && !found.contains(&candidate) {
            found.push(candidate);
        }
        #[cfg(windows)]
        for extension in ["exe", "cmd", "bat"] {
            let win_candidate = dir.join(format!("{name}.{extension}"));
            if is_executable_file(&win_candidate) && !found.contains(&win_candidate) {
                found.push(win_candidate);
            }
        }
    }
    found
}

/// Locate the first matching executable named `name` on `PATH`.
pub fn find_command(name: &str) -> Option<std::path::PathBuf> {
    find_commands(name).into_iter().next()
}

fn is_executable_file(path: &std::path::Path) -> bool {
    let Ok(metadata) = std::fs::metadata(path) else {
        return false;
    };
    if !metadata.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        metadata.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

/// Return a URL string with any embedded username/password replaced by `[REDACTED]`.
pub fn redact_url_credentials(raw: &str) -> Option<String> {
    let mut parsed = url::Url::parse(raw.trim()).ok()?;
    if !parsed.username().is_empty() || parsed.password().is_some() {
        let _ = parsed.set_username("REDACTED");
        let _ = parsed.set_password(None);
        return Some(parsed.to_string().replacen("REDACTED@", "[REDACTED]@", 1));
    }
    Some(parsed.to_string())
}

/// Detect how the current CLI binary was installed based on its executable path.
pub fn detect_install_source(exe: Option<&std::path::Path>) -> &'static str {
    let Some(exe) = exe else {
        return "unknown";
    };
    let lower = exe
        .to_string_lossy()
        .replace('\\', "/")
        .to_ascii_lowercase();
    if lower.contains("/node_modules/")
        && (lower.contains("/@tab-gl/aid-cli/") || lower.contains("/ace-id-cli/"))
    {
        "npm"
    } else if lower.contains("/.cargo/bin/") {
        "cargo"
    } else if lower.contains("/cellar/aid-cli/")
        || lower.contains("/homebrew/cellar/aid-cli/")
        || lower.contains("/linuxbrew/cellar/aid-cli/")
        || lower.contains("/cellar/aid/")
        || lower.contains("/homebrew/cellar/aid/")
        || lower.contains("/linuxbrew/cellar/aid/")
    {
        "homebrew"
    } else if lower.contains("/scoop/apps/aid-cli/")
        || lower.contains("/scoop/apps/aid/")
        || lower.contains("/scoop/shims/")
    {
        "scoop"
    } else {
        "standalone"
    }
}

/// Return the Rust target triple this binary was compiled for (when supported).
pub fn current_target_triple() -> Option<&'static str> {
    match (std::env::consts::OS, std::env::consts::ARCH) {
        ("linux", "x86_64") => Some("x86_64-unknown-linux-gnu"),
        ("linux", "aarch64") => Some("aarch64-unknown-linux-gnu"),
        ("linux", "arm") => Some("armv7-unknown-linux-gnueabihf"),
        ("windows", "x86_64") => Some("x86_64-pc-windows-msvc"),
        ("windows", "aarch64") => Some("aarch64-pc-windows-msvc"),
        ("macos", "aarch64") => Some("aarch64-apple-darwin"),
        ("macos", "x86_64") => Some("x86_64-apple-darwin"),
        ("android", "aarch64") => Some("aarch64-linux-android"),
        ("android", "arm") => Some("armv7-linux-androideabi"),
        ("android", "x86_64") => Some("x86_64-linux-android"),
        _ => None,
    }
}

/// Constant-time-ish string equality for security-sensitive comparisons.
pub fn constant_time_eq(left: &str, right: &str) -> bool {
    let (a, b) = (left.as_bytes(), right.as_bytes());
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64url_matches_rfc4648_vectors() {
        assert_eq!(base64url(b""), "");
        assert_eq!(base64url(b"f"), "Zg");
        assert_eq!(base64url(b"fo"), "Zm8");
        assert_eq!(base64url(b"foo"), "Zm9v");
        assert_eq!(base64url(b"foob"), "Zm9vYg");
        assert_eq!(base64url(b"fooba"), "Zm9vYmE");
        assert_eq!(base64url(b"foobar"), "Zm9vYmFy");
        assert_eq!(base64url(&[0xfb, 0xff]), "-_8");
    }

    #[test]
    fn iso8601_matches_javascript_to_iso_string() {
        assert_eq!(format_iso8601(0), "1970-01-01T00:00:00.000Z");
        assert_eq!(
            format_iso8601(1_700_000_000_123),
            "2023-11-14T22:13:20.123Z"
        );
        assert_eq!(format_iso8601(951_782_400_000), "2000-02-29T00:00:00.000Z");
    }

    #[test]
    fn seconds_match_javascript_number_formatting() {
        assert_eq!(js_seconds(15_000), "15");
        assert_eq!(js_seconds(300), "0.3");
        assert_eq!(js_seconds(2_500), "2.5");
        assert_eq!(js_seconds(1_234), "1.234");
        assert_eq!(js_seconds(300_000), "300");
    }

    #[test]
    fn hex_encodes_lowercase() {
        assert_eq!(hex(&[0x00, 0x0f, 0xff]), "000fff");
    }

    #[test]
    fn sanitize_terminal_text_strips_ansi_and_controls() {
        let dirty = "ok\x1b[31mred\x1b[0m \x1b]0;title\x07line1\nline2\x07";
        assert_eq!(sanitize_terminal_text(dirty, false), "okred line1 line2");
        assert_eq!(sanitize_terminal_text(dirty, true), "okred line1\nline2");
    }

    #[test]
    fn redact_url_credentials_hides_userinfo() {
        assert_eq!(
            redact_url_credentials("http://user:s3cr3t@proxy.example:8080/").as_deref(),
            Some("http://[REDACTED]@proxy.example:8080/")
        );
        assert_eq!(
            redact_url_credentials("https://example.com").as_deref(),
            Some("https://example.com/")
        );
    }

    #[test]
    fn detect_install_source_identifies_managers() {
        use std::path::Path;
        assert_eq!(
            detect_install_source(Some(Path::new(
                "/usr/local/lib/node_modules/@tab-gl/aid-cli/linux/x64/aid"
            ))),
            "npm"
        );
        assert_eq!(
            detect_install_source(Some(Path::new("/home/u/.cargo/bin/aid"))),
            "cargo"
        );
        assert_eq!(
            detect_install_source(Some(Path::new(
                "/opt/homebrew/Cellar/aid-cli/2.1.0/bin/aid"
            ))),
            "homebrew"
        );
        assert_eq!(
            detect_install_source(Some(Path::new(
                r"C:\Users\u\scoop\apps\aid-cli\current\aid.exe"
            ))),
            "scoop"
        );
        assert_eq!(
            detect_install_source(Some(Path::new("/usr/local/bin/aid"))),
            "standalone"
        );
        assert_eq!(detect_install_source(None), "unknown");
    }
}
