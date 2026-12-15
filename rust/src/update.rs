//! Update notices.
//!
//! Tells the user when a newer release exists. It never downloads or installs
//! anything. The notice goes to stderr, only when stderr is a terminal, and never
//! alongside `--json`. The release lookup happens at most once a day; the result
//! (including failure) is cached in the configuration directory.

use std::io::IsTerminal;
use std::path::Path;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::config::{paths, storage};
use crate::http::{is_permitted_download_url, Request};
use crate::util;

pub const DEFAULT_RELEASE_URL: &str = "https://api.github.com/repos/tab-gl/aid-cli/releases/latest";
pub const RELEASES_PAGE: &str = "https://github.com/tab-gl/aid-cli/releases";
/// Test and mirror override. Validated like the SDK release base.
pub const UPDATE_URL_ENV: &str = "AIDC_UPDATE_URL";
/// Set to any value to disable the check entirely.
pub const DISABLE_ENV: &str = "AIDC_NO_UPDATE_CHECK";
pub const CACHE_FILE: &str = "update-check.json";
const CHECK_INTERVAL_MS: i64 = 24 * 60 * 60 * 1000;
const FETCH_TIMEOUT: Duration = Duration::from_secs(2);

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Cache {
    pub checked_at_ms: i64,
    /// Normalised `x.y.z` of the latest release, or `None` if the lookup failed.
    pub latest: Option<String>,
}

/// Parse a plain `x.y.z` version, with an optional leading `v`. Pre-releases and
/// build metadata are rejected: they are never offered as updates.
pub fn parse_version(raw: &str) -> Option<(u64, u64, u64)> {
    let trimmed = raw.trim();
    let trimmed = trimmed.strip_prefix('v').unwrap_or(trimmed);
    let mut parts = trimmed.split('.');
    let mut next = || -> Option<u64> {
        let part = parts.next()?;
        if part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        part.parse().ok()
    };
    let version = (next()?, next()?, next()?);
    if parts.next().is_some() {
        return None;
    }
    Some(version)
}

/// Parse an `x.y.z` version with an optional leading `v` and optional
/// `-prerelease` / `+build` suffix. Returns `(major, minor, patch, is_prerelease)`.
pub fn parse_version_with_prerelease(raw: &str) -> Option<(u64, u64, u64, bool)> {
    let trimmed = raw.trim();
    let trimmed = trimmed.strip_prefix('v').unwrap_or(trimmed);
    let without_build = trimmed.split('+').next()?;
    let (core, is_pre) = match without_build.split_once('-') {
        Some((core, pre)) if !pre.is_empty() => (core, true),
        Some(_) => return None,
        None => (without_build, false),
    };
    let (major, minor, patch) = parse_version(core)?;
    Some((major, minor, patch, is_pre))
}

/// Whether stable `latest` is strictly newer than `current` (which may be a
/// prerelease such as `2.1.0-rc.1`). Pre-release `latest` tags are never newer.
pub fn is_newer(latest: &str, current: &str) -> bool {
    match (
        parse_version(latest),
        parse_version_with_prerelease(current),
    ) {
        (Some(latest), Some((maj, min, pat, is_pre))) => {
            latest > (maj, min, pat) || (latest == (maj, min, pat) && is_pre)
        }
        _ => false,
    }
}

/// Compare two semver strings (with optional leading `v` and optional
/// `-prerelease` identifiers) using SemVer 2.0 precedence (`2.1.0 > 2.1.0-rc.2
/// > 2.1.0-rc.1 > 2.1.0-beta.1 > 2.0.9`).
type ParsedSemver = ((u64, u64, u64), Option<Vec<String>>);

pub fn compare_semver(left: &str, right: &str) -> Option<std::cmp::Ordering> {
    let parse_full = |raw: &str| -> Option<ParsedSemver> {
        let trimmed = raw.trim().strip_prefix('v').unwrap_or(raw.trim());
        let without_build = trimmed.split('+').next()?;
        let (core, pre) = match without_build.split_once('-') {
            Some((core, pre)) if !pre.is_empty() => {
                (core, Some(pre.split('.').map(str::to_string).collect()))
            }
            Some(_) => return None,
            None => (without_build, None),
        };
        Some((parse_version(core)?, pre))
    };

    let (l_core, l_pre) = parse_full(left)?;
    let (r_core, r_pre) = parse_full(right)?;
    if l_core != r_core {
        return Some(l_core.cmp(&r_core));
    }
    Some(match (l_pre, r_pre) {
        (None, None) => std::cmp::Ordering::Equal,
        (None, Some(_)) => std::cmp::Ordering::Greater,
        (Some(_), None) => std::cmp::Ordering::Less,
        (Some(la), Some(rb)) => {
            for (a, b) in la.iter().zip(rb.iter()) {
                let ord = match (a.parse::<u64>(), b.parse::<u64>()) {
                    (Ok(na), Ok(nb)) => na.cmp(&nb),
                    (Ok(_), Err(_)) => std::cmp::Ordering::Less,
                    (Err(_), Ok(_)) => std::cmp::Ordering::Greater,
                    (Err(_), Err(_)) => a.cmp(b),
                };
                if ord != std::cmp::Ordering::Equal {
                    return Some(ord);
                }
            }
            la.len().cmp(&rb.len())
        }
    })
}

/// True when `candidate` (stable or prerelease) is strictly newer than `current`.
pub fn is_newer_any(candidate: &str, current: &str) -> bool {
    compare_semver(candidate, current) == Some(std::cmp::Ordering::Greater)
}

/// The notice to show, if `latest` is newer than `current`.
pub fn notice(current: &str, latest: &str) -> Option<String> {
    if !is_newer(latest, current) {
        return None;
    }
    Some(format!(
        "A new version of ace-id is available ({current} -> {latest}). Release notes: {RELEASES_PAGE}/tag/v{latest}"
    ))
}

/// Whether the release lookup should run again. A clock that moved backwards
/// counts as stale, so a bad clock cannot suppress checks indefinitely.
pub fn should_check(cache: Option<&Cache>, now_ms: i64) -> bool {
    match cache {
        None => true,
        Some(cache) => {
            let age = now_ms - cache.checked_at_ms;
            !(0..CHECK_INTERVAL_MS).contains(&age)
        }
    }
}

/// Core decision, with the lookup injected so it can be tested without a network.
///
/// `fetch` returns the release tag (for example `v2.0.2`), or `None` on failure.
/// Failures are cached too, so an offline machine is not re-queried on every run.
pub fn refresh_and_notice(
    cache_file: &Path,
    now_ms: i64,
    current: &str,
    fetch: impl FnOnce() -> Option<String>,
) -> Option<String> {
    let cached = read_cache(cache_file);
    let cache = if should_check(cached.as_ref(), now_ms) {
        let fresh = Cache {
            checked_at_ms: now_ms,
            latest: fetch().and_then(|tag| normalise(&tag)),
        };
        let _ = write_cache(cache_file, &fresh);
        fresh
    } else {
        cached?
    };
    cache
        .latest
        .as_deref()
        .and_then(|latest| notice(current, latest))
}

fn normalise(tag: &str) -> Option<String> {
    parse_version(tag).map(|(major, minor, patch)| format!("{major}.{minor}.{patch}"))
}

fn read_cache(path: &Path) -> Option<Cache> {
    let raw = storage::read_to_string_checked(path).ok().flatten()?;
    serde_json::from_str(&raw).ok()
}

fn write_cache(path: &Path, cache: &Cache) -> crate::error::Result<()> {
    if let Some(dir) = path.parent() {
        storage::ensure_private_dir(dir)?;
    }
    let value = serde_json::to_value(cache)?;
    storage::write_json_atomic(path, &value, false, storage::PRIVATE_FILE_MODE)
}

/// Ask the release endpoint for the latest tag. Only the `tag_name` field is read;
/// nothing else from the response is printed or stored.
pub fn fetch_latest(url: &str) -> Option<String> {
    let response = Request::new("GET", url, FETCH_TIMEOUT)
        .header("accept", "application/vnd.github+json")
        .header("user-agent", crate::http::USER_AGENT)
        .follow_redirects(3)
        .send()
        .ok()?;
    if !(200..300).contains(&response.status) {
        return None;
    }
    let value: Value = serde_json::from_slice(&response.body).ok()?;
    value.get("tag_name")?.as_str().map(str::to_string)
}

/// Called after a successful command. Prints at most one line to stderr.
pub fn maybe_notify(argv: &[String]) {
    if std::env::var_os(DISABLE_ENV).is_some() || std::env::var_os("CI").is_some() {
        return;
    }
    if !std::io::stderr().is_terminal() || argv.iter().any(|arg| arg == "--json") {
        return;
    }
    let Ok(dir) = paths::config_dir() else {
        return;
    };
    let url = std::env::var(UPDATE_URL_ENV)
        .ok()
        .filter(|url| is_permitted_download_url(url))
        .unwrap_or_else(|| DEFAULT_RELEASE_URL.to_string());

    let message = refresh_and_notice(
        &dir.join(CACHE_FILE),
        util::now_ms(),
        crate::cli::version(),
        || fetch_latest(&url),
    );
    if let Some(message) = message {
        eprintln!("{message}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    fn temp_file(tag: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "ace-update-{tag}-{}-{}",
            std::process::id(),
            util::now_ms()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("update-check.json")
    }

    #[test]
    fn parses_plain_versions_only() {
        assert_eq!(parse_version("v2.0.2"), Some((2, 0, 2)));
        assert_eq!(parse_version("2.0.2"), Some((2, 0, 2)));
        assert_eq!(parse_version("2.0"), None);
        assert_eq!(parse_version("2.0.2.1"), None);
        assert_eq!(parse_version("2.0.2-rc1"), None);
        assert_eq!(parse_version("+2.0.2"), None);
        assert_eq!(parse_version(""), None);
    }

    #[test]
    fn compares_versions_numerically() {
        assert!(is_newer("2.0.2", "2.0.1"));
        assert!(is_newer("2.10.0", "2.9.9"));
        assert!(!is_newer("2.0.1", "2.0.1"));
        assert!(!is_newer("1.9.9", "2.0.0"));
        assert!(!is_newer("garbage", "2.0.1"));
    }

    #[test]
    fn notice_only_when_newer() {
        let text = notice("2.0.1", "2.0.2").unwrap();
        assert!(text.contains("2.0.1 -> 2.0.2"));
        assert!(text.contains("/releases/tag/v2.0.2"));
        assert!(notice("2.0.2", "2.0.2").is_none());
        assert!(notice("2.0.3", "2.0.2").is_none());
    }

    #[test]
    fn checks_at_most_once_per_interval() {
        let now = 10 * CHECK_INTERVAL_MS;
        assert!(should_check(None, now));
        let fresh = Cache {
            checked_at_ms: now - 1000,
            latest: None,
        };
        assert!(!should_check(Some(&fresh), now));
        let stale = Cache {
            checked_at_ms: now - CHECK_INTERVAL_MS,
            latest: None,
        };
        assert!(should_check(Some(&stale), now));
        let future = Cache {
            checked_at_ms: now + 5000,
            latest: None,
        };
        assert!(
            should_check(Some(&future), now),
            "a backwards clock must not suppress checks"
        );
    }

    #[test]
    fn notifies_from_a_fresh_lookup_and_caches_it() {
        let file = temp_file("notify");
        let calls = Cell::new(0);
        let fetch = || {
            calls.set(calls.get() + 1);
            Some("v2.0.2".to_string())
        };
        let now = 5 * CHECK_INTERVAL_MS;

        let first = refresh_and_notice(&file, now, "2.0.1", fetch);
        assert!(first.unwrap().contains("2.0.2"));

        // Within the interval the cache answers and the network is not touched.
        let second = refresh_and_notice(&file, now + 1000, "2.0.1", || {
            calls.set(calls.get() + 1);
            None
        });
        assert!(second.unwrap().contains("2.0.2"));
        assert_eq!(calls.get(), 1);
        let _ = std::fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn failed_lookups_are_cached_and_silent() {
        let file = temp_file("offline");
        let now = 5 * CHECK_INTERVAL_MS;
        assert!(refresh_and_notice(&file, now, "2.0.1", || None).is_none());
        let calls = Cell::new(0);
        let again = refresh_and_notice(&file, now + 1000, "2.0.1", || {
            calls.set(calls.get() + 1);
            None
        });
        assert!(again.is_none());
        assert_eq!(
            calls.get(),
            0,
            "an offline machine must not be re-queried every run"
        );
        let _ = std::fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn corrupt_cache_is_replaced() {
        let file = temp_file("corrupt");
        std::fs::write(&file, "{not json").unwrap();
        let result = refresh_and_notice(&file, 5 * CHECK_INTERVAL_MS, "2.0.1", || {
            Some("v2.0.2".to_string())
        });
        assert!(result.is_some());
        let _ = std::fs::remove_dir_all(file.parent().unwrap());
    }

    #[test]
    fn stable_release_is_newer_than_prerelease_current() {
        assert!(is_newer("2.1.0", "2.1.0-rc.1"));
        assert!(is_newer("2.2.0", "2.1.0-rc.1"));
        assert!(!is_newer("2.0.9", "2.1.0-rc.1"));
        assert!(!is_newer("2.1.0-rc.2", "2.1.0-rc.1"));
    }

    #[test]
    fn non_release_tags_are_ignored() {
        let file = temp_file("prerelease");
        let result = refresh_and_notice(&file, 5 * CHECK_INTERVAL_MS, "2.0.1", || {
            Some("v3.0.0-beta.1".to_string())
        });
        assert!(result.is_none());
        let _ = std::fs::remove_dir_all(file.parent().unwrap());
    }
}
