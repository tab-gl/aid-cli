//! `aid upgrade` — check for and install newer releases of the Ace ID CLI.
//!
//! Package-manager installs delegate to the owning manager (`npm`, `cargo`,
//! `homebrew`, `scoop`). Standalone binaries verify the release `SHA256SUMS`
//! digest before performing an atomic replacement with rollback on failure.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use serde_json::{json, Value};

use crate::config::{paths, storage, Config};
use crate::error::{AidError, Result};
use crate::http::{is_permitted_download_url, Request, USER_AGENT};
use crate::sdk::verify::sha256_bytes;
use crate::terminal::{bold, confirm, dim, info, is_interactive, json_output, success, warn};
use crate::update::{
    is_newer, parse_version, parse_version_with_prerelease, DEFAULT_RELEASE_URL, UPDATE_URL_ENV,
};
use crate::util;

const USAGE: &str = "Usage: aid upgrade [--check] [--version <x.y.z>] [--yes] [--offline] [--json]";
const REPO_API_BASE: &str = "https://api.github.com/repos/tab-gl/aid-cli";
const MAX_BINARY_BYTES: usize = 32 * 1024 * 1024;
const CHECKSUM_FILE: &str = "SHA256SUMS";

pub fn run(argv: &[String]) -> Result<()> {
    let mut check_only = false;
    let mut target_version: Option<String> = None;
    let mut assume_yes = false;
    let mut offline = false;
    let mut as_json = false;

    let mut i = 0;
    while i < argv.len() {
        match argv[i].as_str() {
            "--help" | "-h" | "help" => {
                println!(
                    "\
{USAGE}

OPTIONS
  --check              Check whether a newer release is available without modifying anything
  --version <x.y.z>    Install or inspect a specific release version (supports -rc.N)
  --yes, -y            Proceed without an interactive confirmation prompt
  --offline            Use only cached metadata and skip network requests
  --json               Emit machine-readable JSON output"
                );
                return Ok(());
            }
            "--check" => check_only = true,
            "--yes" | "-y" => assume_yes = true,
            "--offline" => offline = true,
            "--json" => as_json = true,
            "--version" => {
                let Some(value) = argv.get(i + 1) else {
                    return Err(AidError::new(format!(
                        "--version requires a value.\n{USAGE}"
                    )));
                };
                target_version = Some(value.clone());
                i += 1;
            }
            other if other.starts_with("--version=") => {
                let value = &other["--version=".len()..];
                if value.is_empty() {
                    return Err(AidError::new(format!(
                        "--version requires a value.\n{USAGE}"
                    )));
                }
                target_version = Some(value.to_string());
            }
            other => {
                return Err(AidError::new(format!(
                    "Unknown flag for `aid upgrade`: {other}\n{USAGE}"
                )));
            }
        }
        i += 1;
    }

    if let Some(version) = target_version.take() {
        let normalized = version.trim().strip_prefix('v').unwrap_or(version.trim());
        if parse_version_with_prerelease(normalized).is_none() {
            return Err(AidError::new(format!(
                "Invalid version `{version}`. Expected semver such as 2.1.0 or 2.1.0-rc.1."
            )));
        }
        target_version = Some(normalized.to_string());
    }

    let current = crate::cli::version();
    let exe_path = std::env::current_exe().ok();
    let source = util::detect_install_source(exe_path.as_deref());

    if offline {
        let cached = read_cached_latest();
        let update_available = cached
            .as_deref()
            .is_some_and(|latest| is_newer(latest, current));
        if as_json {
            json_output(&json!({
                "schema_version": 1,
                "current_version": current,
                "latest_version": cached,
                "update_available": update_available,
                "install_source": source,
                "offline": true,
                "upgraded": false,
            }));
        } else if let Some(latest) = &cached {
            if update_available {
                info(&format!("Cached latest release is v{latest} (current: v{current}). Re-run without --offline to upgrade."));
            } else {
                success(&format!(
                    "v{current} matches or exceeds cached release v{latest}."
                ));
            }
        } else {
            warn("Offline mode enabled and no cached update metadata was found.");
        }
        if check_only {
            return Ok(());
        }
        return Err(AidError::new(
            "Cannot upgrade while --offline is enabled. Run without --offline to install.",
        ));
    }

    let config = Config::from_env()?;
    let release = fetch_release(&config, target_version.as_deref())?;
    let desired = target_version
        .clone()
        .unwrap_or_else(|| release.version.clone());

    let needs_upgrade = if target_version.is_some() {
        desired != current
    } else {
        is_newer(&desired, current)
    };

    if check_only || !needs_upgrade {
        if as_json {
            json_output(&json!({
                "schema_version": 1,
                "current_version": current,
                "latest_version": desired,
                "update_available": needs_upgrade,
                "install_source": source,
                "offline": false,
                "upgraded": false,
                "command": delegated_command_string(source, target_version.as_deref()),
            }));
        } else if !needs_upgrade {
            success(&format!("Ace ID CLI is already at v{current}."));
        } else {
            println!("{}", bold("Update Available"));
            println!("  {:<18} v{current}", dim("Current:"));
            println!("  {:<18} v{desired}", dim("Available:"));
            println!("  {:<18} {source}", dim("Install source:"));
            if let Some(cmd) = delegated_command_string(source, target_version.as_deref()) {
                println!("  {:<18} {cmd}", dim("Upgrade command:"));
            } else {
                println!("  {:<18} aid upgrade --yes", dim("Upgrade command:"));
            }
        }
        return Ok(());
    }

    match source {
        "npm" | "cargo" | "homebrew" | "scoop" => {
            let (program, args) = delegated_command(source, target_version.as_deref());
            let display_cmd = format!("{program} {}", args.join(" "));
            let should_run = if assume_yes {
                true
            } else if !as_json && is_interactive() {
                confirm(&format!(
                    "Upgrade Ace ID CLI from v{current} to v{desired} using `{display_cmd}`? [y/N] "
                ))?
            } else {
                false
            };

            if !should_run {
                if as_json {
                    json_output(&json!({
                        "schema_version": 1,
                        "current_version": current,
                        "latest_version": desired,
                        "update_available": true,
                        "install_source": source,
                        "upgraded": false,
                        "command": display_cmd,
                    }));
                } else {
                    info(&format!("Run `{display_cmd}` (or re-run with --yes) to upgrade."));
                }
                return Ok(());
            }

            if !as_json {
                info(&format!("Running `{display_cmd}`..."));
            }
            let status = Command::new(&program)
                .args(&args)
                .status()
                .map_err(|err| AidError::new(format!("Could not run `{program}`: {err}")))?;
            if !status.success() {
                return Err(AidError::new(format!(
                    "`{display_cmd}` exited with status {}.",
                    status.code().unwrap_or(1)
                )));
            }
            if as_json {
                json_output(&json!({
                    "schema_version": 1,
                    "current_version": current,
                    "latest_version": desired,
                    "update_available": true,
                    "install_source": source,
                    "upgraded": true,
                    "command": display_cmd,
                }));
            } else {
                success(&format!("Upgraded Ace ID CLI to v{desired}."));
            }
            Ok(())
        }
        "standalone" => {
            let Some(current_exe) = exe_path else {
                return Err(AidError::new(
                    "Could not locate the running aid executable.",
                ));
            };
            let asset_name = current_target_asset().ok_or_else(|| {
                AidError::new(format!(
                    "No prebuilt release asset name is registered for this platform ({}/{}).",
                    std::env::consts::OS,
                    std::env::consts::ARCH
                ))
            })?;
            let should_run = if assume_yes {
                true
            } else if !as_json && is_interactive() {
                confirm(&format!(
                    "Download, verify SHA-256, and replace {} with v{desired}? [y/N] ",
                    current_exe.display()
                ))?
            } else {
                false
            };

            if !should_run {
                if as_json {
                    json_output(&json!({
                        "schema_version": 1,
                        "current_version": current,
                        "latest_version": desired,
                        "update_available": true,
                        "install_source": source,
                        "upgraded": false,
                        "asset": asset_name,
                    }));
                } else {
                    info(&format!(
                        "Re-run `aid upgrade --yes` to download and replace {} with v{desired}.",
                        current_exe.display()
                    ));
                }
                return Ok(());
            }

            install_standalone(&config, &release, asset_name, &current_exe)?;
            if as_json {
                json_output(&json!({
                    "schema_version": 1,
                    "current_version": current,
                    "latest_version": desired,
                    "update_available": true,
                    "install_source": source,
                    "upgraded": true,
                    "asset": asset_name,
                }));
            } else {
                success(&format!("Upgraded Ace ID CLI to v{desired}."));
            }
            Ok(())
        }
        _ => Err(AidError::new(format!(
            "Could not determine how `aid` was installed. Download v{desired} from https://github.com/tab-gl/aid-cli/releases."
        ))),
    }
}

struct ReleaseInfo {
    version: String,
    assets: Vec<(String, String)>,
}

fn fetch_release(config: &Config, explicit_version: Option<&str>) -> Result<ReleaseInfo> {
    let url = if let Some(version) = explicit_version {
        if let Ok(override_url) = std::env::var(UPDATE_URL_ENV) {
            let trimmed = override_url.trim().trim_end_matches('/');
            if is_permitted_download_url(trimmed) {
                trimmed.to_string()
            } else {
                format!("{REPO_API_BASE}/releases/tags/v{version}")
            }
        } else {
            format!("{REPO_API_BASE}/releases/tags/v{version}")
        }
    } else {
        std::env::var(UPDATE_URL_ENV)
            .ok()
            .map(|v| v.trim().to_string())
            .filter(|v| is_permitted_download_url(v))
            .unwrap_or_else(|| DEFAULT_RELEASE_URL.to_string())
    };

    let response = Request::new(
        "GET",
        &url,
        config.request_timeout.max(Duration::from_secs(5)),
    )
    .header("accept", "application/vnd.github+json")
    .header("user-agent", USER_AGENT)
    .follow_redirects(5)
    .send()
    .map_err(|err| AidError::new(format!("Could not fetch release metadata: {err}")))?;

    if !(200..300).contains(&response.status) {
        return Err(AidError::new(format!(
            "Release lookup returned HTTP {}.",
            response.status
        )));
    }
    let body: Value = serde_json::from_slice(&response.body)
        .map_err(|_| AidError::new("Release metadata was not valid JSON."))?;
    let tag = body
        .get("tag_name")
        .and_then(Value::as_str)
        .ok_or_else(|| AidError::new("Release metadata did not include tag_name."))?;
    let normalized = tag.trim().strip_prefix('v').unwrap_or(tag.trim());
    if explicit_version.is_some() {
        if parse_version_with_prerelease(normalized).is_none() {
            return Err(AidError::new(format!("Unexpected release tag `{tag}`.")));
        }
    } else if parse_version(normalized).is_none() {
        return Err(AidError::new(format!(
            "Latest release tag `{tag}` is not a stable semver version."
        )));
    }

    let mut assets = Vec::new();
    if let Some(items) = body.get("assets").and_then(Value::as_array) {
        for item in items {
            if let (Some(name), Some(download_url)) = (
                item.get("name").and_then(Value::as_str),
                item.get("browser_download_url").and_then(Value::as_str),
            ) {
                if is_permitted_download_url(download_url) {
                    assets.push((name.to_string(), download_url.to_string()));
                }
            }
        }
    }

    Ok(ReleaseInfo {
        version: normalized.to_string(),
        assets,
    })
}

fn read_cached_latest() -> Option<String> {
    let path = paths::update_cache_file().ok()?;
    let raw = storage::read_to_string_checked(&path).ok().flatten()?;
    let value: Value = serde_json::from_str(&raw).ok()?;
    value.get("latest")?.as_str().map(str::to_string)
}

fn delegated_command(source: &str, version: Option<&str>) -> (String, Vec<String>) {
    match source {
        "npm" => {
            let pkg = match version {
                Some(v) => format!("@tab-gl/aid-cli@{v}"),
                None => "@tab-gl/aid-cli@latest".to_string(),
            };
            let exe = if cfg!(windows) { "npm.cmd" } else { "npm" };
            (
                exe.to_string(),
                vec!["install".to_string(), "-g".to_string(), pkg],
            )
        }
        "cargo" => {
            let mut args = vec![
                "install".to_string(),
                "aid-cli".to_string(),
                "--locked".to_string(),
            ];
            if let Some(v) = version {
                args.push("--version".to_string());
                args.push(v.to_string());
            }
            ("cargo".to_string(), args)
        }
        "homebrew" => (
            "brew".to_string(),
            vec!["upgrade".to_string(), "aid".to_string()],
        ),
        "scoop" => (
            "scoop".to_string(),
            vec!["update".to_string(), "aid".to_string()],
        ),
        _ => (String::new(), Vec::new()),
    }
}

fn delegated_command_string(source: &str, version: Option<&str>) -> Option<String> {
    if !matches!(source, "npm" | "cargo" | "homebrew" | "scoop") {
        return None;
    }
    let (exe, args) = delegated_command(source, version);
    Some(format!("{exe} {}", args.join(" ")))
}

fn current_target_asset() -> Option<&'static str> {
    match (std::env::consts::OS, std::env::consts::ARCH) {
        ("linux", "x86_64") => Some("aid-x86_64-unknown-linux-gnu"),
        ("linux", "aarch64") => Some("aid-aarch64-unknown-linux-gnu"),
        ("linux", "arm") => Some("aid-armv7-unknown-linux-gnueabihf"),
        ("macos", "aarch64") => Some("aid-aarch64-apple-darwin"),
        ("macos", "x86_64") => Some("aid-x86_64-apple-darwin"),
        ("windows", "x86_64") => Some("aid-x86_64-pc-windows-msvc.exe"),
        ("windows", "aarch64") => Some("aid-aarch64-pc-windows-msvc.exe"),
        ("android", "aarch64") => Some("aid-aarch64-linux-android"),
        ("android", "arm") => Some("aid-armv7-linux-androideabi"),
        ("android", "x86_64") => Some("aid-x86_64-linux-android"),
        _ => None,
    }
}

fn parse_checksum(contents: &str, asset_name: &str) -> Option<String> {
    for line in contents.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let hash = parts.next()?;
        let name = parts.next()?.trim_start_matches('*');
        if name == asset_name && hash.len() == 64 && hash.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Some(hash.to_ascii_lowercase());
        }
    }
    None
}

fn install_standalone(
    config: &Config,
    release: &ReleaseInfo,
    asset_name: &str,
    current_exe: &Path,
) -> Result<()> {
    let checksum_url = release
        .assets
        .iter()
        .find(|(name, _)| name == CHECKSUM_FILE)
        .map(|(_, url)| url.as_str())
        .ok_or_else(|| {
            AidError::new(format!(
                "Release v{} does not publish {CHECKSUM_FILE}; refusing unverified upgrade.",
                release.version
            ))
        })?;
    let binary_url = release
        .assets
        .iter()
        .find(|(name, _)| name == asset_name)
        .map(|(_, url)| url.as_str())
        .ok_or_else(|| {
            AidError::new(format!(
                "Release v{} does not include asset {asset_name}.",
                release.version
            ))
        })?;

    let checksum_resp = Request::new("GET", checksum_url, config.request_timeout)
        .header("user-agent", USER_AGENT)
        .follow_redirects(5)
        .send()
        .map_err(|err| AidError::new(format!("Could not download {CHECKSUM_FILE}: {err}")))?;
    if !(200..300).contains(&checksum_resp.status) {
        return Err(AidError::new(format!(
            "Failed to download {CHECKSUM_FILE} (HTTP {}).",
            checksum_resp.status
        )));
    }
    let checksum_text = String::from_utf8(checksum_resp.body)
        .map_err(|_| AidError::new(format!("{CHECKSUM_FILE} was not valid UTF-8.")))?;
    let expected = parse_checksum(&checksum_text, asset_name).ok_or_else(|| {
        AidError::new(format!(
            "{CHECKSUM_FILE} does not list a valid SHA-256 entry for {asset_name}."
        ))
    })?;

    let bin_resp = Request::new(
        "GET",
        binary_url,
        config.request_timeout.max(Duration::from_secs(60)),
    )
    .header("user-agent", USER_AGENT)
    .follow_redirects(5)
    .body_limit(MAX_BINARY_BYTES)
    .send()
    .map_err(|err| AidError::new(format!("Could not download {asset_name}: {err}")))?;
    if !(200..300).contains(&bin_resp.status) {
        return Err(AidError::new(format!(
            "Failed to download {asset_name} (HTTP {}).",
            bin_resp.status
        )));
    }

    let actual = sha256_bytes(&bin_resp.body);
    if actual != expected {
        return Err(AidError::new(format!(
            "SHA-256 checksum mismatch for {asset_name}. Upgrade was aborted without modifying the installed binary."
        )));
    }

    let parent = current_exe.parent().ok_or_else(|| {
        AidError::new("Could not determine parent directory of the running executable.")
    })?;
    let mut nonce = [0u8; 6];
    getrandom::getrandom(&mut nonce)
        .map_err(|err| AidError::new(format!("Could not generate staging name: {err}")))?;
    let staged: PathBuf = parent.join(format!(".aid-upgrade-{}.tmp", util::hex(&nonce)));
    let backup: PathBuf = parent.join(format!(".aid-backup-{}.tmp", util::hex(&nonce)));

    storage::write_atomic(&staged, &bin_resp.body, 0o755)?;
    let _ = fs::copy(current_exe, &backup);

    if let Err(err) = storage::replace_file(&staged, current_exe) {
        let _ = fs::remove_file(&staged);
        if backup.exists() {
            let _ = storage::replace_file(&backup, current_exe);
        }
        return Err(AidError::new(format!(
            "Could not replace {}: {}",
            current_exe.display(),
            err.message()
        )));
    }
    let _ = fs::remove_file(&backup);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_sha256sums_entries() {
        let digest = "a".repeat(64);
        let sums = format!(
            "# comment\n{digest}  aid-x86_64-unknown-linux-gnu\n{digest} *aid-x86_64-pc-windows-msvc.exe\n"
        );
        assert_eq!(
            parse_checksum(&sums, "aid-x86_64-unknown-linux-gnu").as_deref(),
            Some(digest.as_str())
        );
        assert_eq!(
            parse_checksum(&sums, "aid-x86_64-pc-windows-msvc.exe").as_deref(),
            Some(digest.as_str())
        );
        assert_eq!(parse_checksum(&sums, "missing"), None);
    }

    #[test]
    fn builds_delegated_upgrade_commands() {
        let cmd = delegated_command_string("npm", Some("2.1.0")).unwrap();
        assert!(cmd.contains("@tab-gl/aid-cli@2.1.0"));
        assert_eq!(
            delegated_command_string("cargo", Some("2.1.0")).as_deref(),
            Some("cargo install aid-cli --locked --version 2.1.0")
        );
        assert_eq!(delegated_command_string("standalone", None), None);
    }
}
