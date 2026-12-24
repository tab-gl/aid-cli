//! Authentication, network, and update checks (strictly read-only).

use std::fs;
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::api::url::resolve_api_url;
use crate::auth::token::{self, TokenInspection};
use crate::config::storage;
use crate::doctor::{repair, Category, CheckResult, DoctorContext};
use crate::http::{is_permitted_download_url, HttpError, Request};
use crate::update::{self, Cache, DEFAULT_RELEASE_URL, DISABLE_ENV, UPDATE_URL_ENV};
use crate::util;

const PROBE_BODY_LIMIT: usize = 256 * 1024;
const PROBE_MAX_TIMEOUT: Duration = Duration::from_secs(5);

pub fn check_auth(ctx: &DoctorContext) -> Vec<CheckResult> {
    let mut results = Vec::new();
    let Some(tokens_path) = ctx.tokens_file() else {
        results.push(CheckResult::skipped(
            "auth.session",
            Category::Auth,
            "Stored session",
            "Skipped because configuration directory is unavailable.",
        ));
        return results;
    };

    let inspection = token::inspect_from(&tokens_path);
    let session_check = match inspection {
        TokenInspection::Missing => CheckResult::warning(
            "auth.session",
            Category::Auth,
            "Stored session",
            "Not signed in (no tokens.json found).",
        )
        .with_remediation("Run `aid login` to authenticate."),
        TokenInspection::InvalidFileType => CheckResult::fail(
            "auth.session",
            Category::Auth,
            "Stored session",
            "tokens.json is a symlink or non-regular file.",
        )
        .with_remediation("Remove the unsafe symlink manually and run `aid login`."),
        TokenInspection::Unreadable(err) => CheckResult::fail(
            "auth.session",
            Category::Auth,
            "Stored session",
            format!("Could not read tokens.json: {err}"),
        ),
        TokenInspection::InvalidJson | TokenInspection::InvalidData => CheckResult::fail(
            "auth.session",
            Category::Auth,
            "Stored session",
            "Stored session is invalid or corrupted.",
        )
        .with_remediation("Run `aid login` to create a fresh session."),
        TokenInspection::Valid(tokens) => {
            let now = util::now_ms();
            let has_refresh = tokens.refresh_token.is_some();
            let issuer_match = ctx
                .config
                .as_ref()
                .map(|cfg| tokens.belongs_to(&cfg.issuer))
                .unwrap_or(true);
            let leeway = ctx
                .config
                .as_ref()
                .map(|cfg| cfg.refresh_leeway_ms)
                .unwrap_or(crate::config::DEFAULT_REFRESH_LEEWAY_MS);

            let mut check = if !issuer_match {
                let stored = tokens.issuer.as_deref().unwrap_or("(unknown)");
                let active = ctx
                    .config
                    .as_ref()
                    .map(|c| c.issuer.as_str())
                    .unwrap_or("(unknown)");
                CheckResult::fail(
                    "auth.session",
                    Category::Auth,
                    "Stored session",
                    format!("Session belongs to {stored}, but active issuer is {active}."),
                )
                .with_remediation("Run `aid login` for the active issuer or update AIDC_ISSUER.")
            } else if let Some(expires_at) = tokens.expires_at {
                if expires_at <= now && !has_refresh {
                    CheckResult::fail(
                        "auth.session",
                        Category::Auth,
                        "Stored session",
                        "Access token is expired and no refresh token is stored.",
                    )
                    .with_remediation("Run `aid login` to sign in again.")
                } else if expires_at <= now {
                    CheckResult::warning(
                        "auth.session",
                        Category::Auth,
                        "Stored session",
                        "Access token is expired; a refresh token is available (not refreshed in read-only mode).",
                    )
                    .with_remediation("Run `aid test-auth` or any API command to refresh automatically.")
                } else if now.saturating_add(leeway) >= expires_at {
                    CheckResult::warning(
                        "auth.session",
                        Category::Auth,
                        "Stored session",
                        "Access token expires soon.",
                    )
                } else {
                    let remaining_min = (expires_at - now) / 60_000;
                    CheckResult::pass(
                        "auth.session",
                        Category::Auth,
                        "Stored session",
                        format!("Valid session (expires in ~{remaining_min}m)."),
                    )
                }
            } else if has_refresh {
                CheckResult::warning(
                    "auth.session",
                    Category::Auth,
                    "Stored session",
                    "Stored session has no expiry timestamp; a refresh token is present.",
                )
            } else {
                CheckResult::warning(
                    "auth.session",
                    Category::Auth,
                    "Stored session",
                    "Stored session has no expiry timestamp or refresh token.",
                )
            };

            // Metadata only — never emit token values.
            check = check.with_evidence("has_refresh_token", has_refresh);
            check = check.with_evidence("has_id_token", tokens.id_token.is_some());
            if let Some(issuer) = &tokens.issuer {
                check = check.with_evidence("issuer", issuer.clone());
            } else {
                check = check.with_evidence("issuer", "(unpinned legacy v1)");
            }
            if let Some(scope) = &tokens.scope {
                check = check.with_evidence("scope", scope.clone());
            }
            if let Some(expires_at) = tokens.expires_at {
                check = check.with_evidence("expires_at", util::format_iso8601(expires_at));
            }
            check
        }
    };
    results.push(session_check);
    results.push(check_token_permissions(&tokens_path));
    results.push(check_session_lock(&token::lock_path_for(&tokens_path)));
    results
}

fn check_token_permissions(path: &std::path::Path) -> CheckResult {
    match fs::symlink_metadata(path) {
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => CheckResult::skipped(
            "auth.token_permissions",
            Category::Auth,
            "Token storage permissions",
            "No token file present.",
        ),
        Err(err) => CheckResult::fail(
            "auth.token_permissions",
            Category::Auth,
            "Token storage permissions",
            format!("Could not inspect tokens.json: {err}"),
        ),
        Ok(meta) if meta.file_type().is_symlink() || !meta.file_type().is_file() => {
            CheckResult::skipped(
                "auth.token_permissions",
                Category::Auth,
                "Token storage permissions",
                "Skipped because tokens.json is not a regular file.",
            )
        }
        Ok(meta) => {
            #[cfg(unix)]
            {
                let mode = super::unix_mode(&meta);
                if mode & 0o077 != 0 {
                    return CheckResult::warning(
                        "auth.token_permissions",
                        Category::Auth,
                        "Token storage permissions",
                        format!("Token file mode is {mode:04o}; expected 0600."),
                    )
                    .with_evidence("mode", format!("{mode:04o}"))
                    .with_evidence("expected_mode", "0600")
                    .with_remediation("Run `aid doctor --fix` or `chmod 0600` on tokens.json.")
                    .with_repair(repair::FIX_TOKEN_PERMISSIONS);
                }
                CheckResult::pass(
                    "auth.token_permissions",
                    Category::Auth,
                    "Token storage permissions",
                    format!("Mode {mode:04o}."),
                )
                .with_evidence("mode", format!("{mode:04o}"))
            }
            #[cfg(not(unix))]
            {
                let _ = meta;
                CheckResult::skipped(
                    "auth.token_permissions",
                    Category::Auth,
                    "Token storage permissions",
                    "POSIX mode checks are not applicable on this platform.",
                )
            }
        }
    }
}

fn check_session_lock(lock: &std::path::Path) -> CheckResult {
    match fs::symlink_metadata(lock) {
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => CheckResult::pass(
            "auth.session_lock",
            Category::Auth,
            "Session lock",
            "No lock file present.",
        ),
        Err(err) => CheckResult::warning(
            "auth.session_lock",
            Category::Auth,
            "Session lock",
            format!("Could not inspect session lock: {err}"),
        ),
        Ok(meta) if meta.file_type().is_symlink() || !meta.file_type().is_file() => {
            CheckResult::fail(
                "auth.session_lock",
                Category::Auth,
                "Session lock",
                "tokens.json.lock is a symlink or non-regular file.",
            )
            .with_remediation("Remove the unsafe symlink manually.")
        }
        Ok(meta) => {
            #[cfg(unix)]
            {
                let mode = super::unix_mode(&meta);
                if mode & 0o077 != 0 {
                    return CheckResult::warning(
                        "auth.session_lock",
                        Category::Auth,
                        "Session lock",
                        format!("Lock file mode is {mode:04o}; expected 0600."),
                    )
                    .with_evidence("mode", format!("{mode:04o}"))
                    .with_remediation("Run `aid doctor --fix` to restrict lock file permissions.")
                    .with_repair(repair::FIX_LOCK_PERMISSIONS);
                }
            }
            #[cfg(not(unix))]
            let _ = meta;

            match token::is_lock_held(lock) {
                Some(true) => CheckResult::warning(
                    "auth.session_lock",
                    Category::Auth,
                    "Session lock",
                    "Session lock is currently held by another `aid` process.",
                ),
                Some(false) => CheckResult::pass(
                    "auth.session_lock",
                    Category::Auth,
                    "Session lock",
                    "Session lock is free.",
                ),
                None => CheckResult::pass(
                    "auth.session_lock",
                    Category::Auth,
                    "Session lock",
                    "Lock file exists (status could not be probed).",
                ),
            }
        }
    }
}

pub fn check_network(ctx: &DoctorContext) -> Vec<CheckResult> {
    if ctx.offline {
        return vec![
            CheckResult::skipped(
                "network.issuer_reachability",
                Category::Network,
                "Issuer reachability",
                "Skipped in offline mode.",
            ),
            CheckResult::skipped(
                "network.api_session",
                Category::Network,
                "API session check",
                "Skipped in offline mode.",
            ),
        ];
    }

    let Ok(config) = &ctx.config else {
        return vec![
            CheckResult::skipped(
                "network.issuer_reachability",
                Category::Network,
                "Issuer reachability",
                "Skipped because runtime configuration is invalid.",
            ),
            CheckResult::skipped(
                "network.api_session",
                Category::Network,
                "API session check",
                "Skipped because runtime configuration is invalid.",
            ),
        ];
    };

    let timeout = config.request_timeout.min(PROBE_MAX_TIMEOUT);
    let discovery_url = format!("{}/.well-known/openid-configuration", config.issuer);
    let started = Instant::now();
    let mut request =
        Request::new("GET", &discovery_url, timeout).header("accept", "application/json");
    request.body_limit = PROBE_BODY_LIMIT;
    let reachable_check = match request.send() {
        Ok(response) => {
            let latency_ms = started.elapsed().as_millis() as u64;
            let tls = config.issuer_url.scheme() == "https";
            if (200..300).contains(&response.status) {
                CheckResult::pass(
                    "network.issuer_reachability",
                    Category::Network,
                    "Issuer reachability",
                    format!("Reachable (HTTP {}, {latency_ms}ms).", response.status),
                )
            } else if response.status == 404 {
                CheckResult::warning(
                    "network.issuer_reachability",
                    Category::Network,
                    "Issuer reachability",
                    format!("Issuer responded HTTP 404 on discovery endpoint ({latency_ms}ms)."),
                )
            } else {
                CheckResult::fail(
                    "network.issuer_reachability",
                    Category::Network,
                    "Issuer reachability",
                    format!("Issuer returned HTTP {} ({latency_ms}ms).", response.status),
                )
                .with_remediation("Verify AIDC_ISSUER and your network or proxy settings.")
            }
            .with_evidence("status", response.status)
            .with_evidence("latency_ms", latency_ms)
            .with_evidence("tls", tls)
        }
        Err(HttpError::Timeout) => CheckResult::fail(
            "network.issuer_reachability",
            Category::Network,
            "Issuer reachability",
            format!(
                "Timed out after {}s.",
                util::js_seconds(timeout.as_millis() as u64)
            ),
        )
        .with_remediation(
            "Check connectivity, firewall/proxy settings, or increase AIDC_REQUEST_TIMEOUT_MS.",
        ),
        Err(HttpError::Redirect(_)) => CheckResult::fail(
            "network.issuer_reachability",
            Category::Network,
            "Issuer reachability",
            "Issuer redirected unexpectedly (refused).",
        )
        .with_remediation("Verify AIDC_ISSUER points directly at the canonical issuer URL."),
        Err(HttpError::BodyTooLarge(_)) => CheckResult::warning(
            "network.issuer_reachability",
            Category::Network,
            "Issuer reachability",
            "Discovery response exceeded size limit.",
        ),
        Err(HttpError::Transport(msg)) => CheckResult::fail(
            "network.issuer_reachability",
            Category::Network,
            "Issuer reachability",
            format!("Could not reach issuer: {msg}"),
        )
        .with_remediation("Check DNS, TLS, connectivity, and proxy environment variables."),
    };

    // Read-only `/me` probe only when a non-expired token for this issuer exists.
    // Never refreshes tokens and never clears them on 401.
    let api_check = probe_api_session(ctx, config, timeout);
    vec![reachable_check, api_check]
}

fn probe_api_session(
    ctx: &DoctorContext,
    config: &crate::config::Config,
    timeout: Duration,
) -> CheckResult {
    let Some(tokens_path) = ctx.tokens_file() else {
        return CheckResult::skipped(
            "network.api_session",
            Category::Network,
            "API session check",
            "Skipped because configuration directory is unavailable.",
        );
    };
    let TokenInspection::Valid(tokens) = token::inspect_from(&tokens_path) else {
        return CheckResult::skipped(
            "network.api_session",
            Category::Network,
            "API session check",
            "Skipped (no valid local session).",
        );
    };
    if !tokens.belongs_to(&config.issuer) {
        return CheckResult::skipped(
            "network.api_session",
            Category::Network,
            "API session check",
            "Skipped (stored session belongs to another issuer).",
        );
    }
    if tokens
        .expires_at
        .is_some_and(|expires_at| expires_at <= util::now_ms())
    {
        return CheckResult::skipped(
            "network.api_session",
            Category::Network,
            "API session check",
            "Skipped (access token expired; doctor does not refresh tokens).",
        );
    }
    let Ok(url) = resolve_api_url(config, "/me") else {
        return CheckResult::fail(
            "network.api_session",
            Category::Network,
            "API session check",
            "Could not resolve /me against AIDC_ISSUER.",
        );
    };

    let started = Instant::now();
    let mut request = Request::new("GET", &url, timeout)
        .header("authorization", format!("Bearer {}", tokens.access_token))
        .header("accept", "application/json");
    request.body_limit = PROBE_BODY_LIMIT;
    match request.send() {
        Ok(response) => {
            let latency_ms = started.elapsed().as_millis() as u64;
            if (200..300).contains(&response.status) {
                let mut check = CheckResult::pass(
                    "network.api_session",
                    Category::Network,
                    "API session check",
                    format!(
                        "Session accepted by /me (HTTP {}, {latency_ms}ms).",
                        response.status
                    ),
                )
                .with_evidence("status", response.status)
                .with_evidence("latency_ms", latency_ms);
                if let Ok(value) = serde_json::from_slice::<Value>(&response.body) {
                    if let Some(sub) = value.get("sub").and_then(Value::as_str) {
                        check = check.with_evidence("sub", sub);
                    }
                }
                check
            } else if response.status == 401 {
                CheckResult::fail(
                    "network.api_session",
                    Category::Network,
                    "API session check",
                    "Server rejected the access token (HTTP 401; local session left untouched).",
                )
                .with_evidence("status", response.status)
                .with_remediation("Run `aid login` to refresh your credentials.")
            } else {
                CheckResult::warning(
                    "network.api_session",
                    Category::Network,
                    "API session check",
                    format!("/me returned HTTP {} ({latency_ms}ms).", response.status),
                )
                .with_evidence("status", response.status)
            }
        }
        Err(HttpError::Timeout) => CheckResult::warning(
            "network.api_session",
            Category::Network,
            "API session check",
            "Timed out querying /me.",
        ),
        Err(HttpError::Redirect(_)) => CheckResult::fail(
            "network.api_session",
            Category::Network,
            "API session check",
            "/me redirected unexpectedly (credentials not forwarded).",
        ),
        Err(HttpError::BodyTooLarge(_)) => CheckResult::warning(
            "network.api_session",
            Category::Network,
            "API session check",
            "/me response exceeded size limit.",
        ),
        Err(HttpError::Transport(msg)) => CheckResult::warning(
            "network.api_session",
            Category::Network,
            "API session check",
            format!("Could not reach /me: {msg}"),
        ),
    }
}

pub fn check_updates(ctx: &DoctorContext) -> Vec<CheckResult> {
    let mut results = Vec::new();
    let mut cached: Option<Cache> = None;

    if let Some(cache_path) = ctx.update_cache_file() {
        let cache_check = match storage::read_to_string_checked(&cache_path) {
            Ok(None) => CheckResult::pass(
                "updates.cache",
                Category::Updates,
                "Update cache",
                "No update cache yet.",
            ),
            Ok(Some(raw)) => match serde_json::from_str::<Cache>(&raw) {
                Ok(parsed) => {
                    let checked_at = util::format_iso8601(parsed.checked_at_ms);
                    let latest_label = parsed
                        .latest
                        .clone()
                        .unwrap_or_else(|| "(none)".to_string());
                    cached = Some(parsed);
                    CheckResult::pass(
                        "updates.cache",
                        Category::Updates,
                        "Update cache",
                        format!("Valid cache (last checked {checked_at})."),
                    )
                    .with_evidence("checked_at", checked_at)
                    .with_evidence("latest", latest_label)
                }
                Err(_) => CheckResult::warning(
                    "updates.cache",
                    Category::Updates,
                    "Update cache",
                    "Update cache contains invalid JSON.",
                )
                .with_remediation("Run `aid doctor --fix` or `aid cache clean --update`.")
                .with_repair(repair::CLEAR_CORRUPT_UPDATE_CACHE),
            },
            Err(err) if err.message() == "INVALID_FILE_TYPE" => CheckResult::fail(
                "updates.cache",
                Category::Updates,
                "Update cache",
                "update-check.json is a symlink or non-regular file.",
            )
            .with_remediation("Remove the unsafe symlink manually."),
            Err(err) => CheckResult::warning(
                "updates.cache",
                Category::Updates,
                "Update cache",
                format!("Could not read update cache: {}", err.message()),
            ),
        };
        results.push(cache_check);
    } else {
        results.push(CheckResult::skipped(
            "updates.cache",
            Category::Updates,
            "Update cache",
            "Skipped because configuration directory is unavailable.",
        ));
    }

    let current = crate::cli::version();
    if ctx.offline {
        results.push(CheckResult::skipped(
            "updates.availability",
            Category::Updates,
            "CLI version currency",
            format!("Skipped in offline mode (current: {current})."),
        ));
        return results;
    }
    if ctx.env(DISABLE_ENV).is_some() {
        results.push(CheckResult::skipped(
            "updates.availability",
            Category::Updates,
            "CLI version currency",
            format!("Disabled via {DISABLE_ENV} (current: {current})."),
        ));
        return results;
    }

    // Reuse a fresh cached lookup to avoid redundant network traffic, and never
    // write to the cache during `aid doctor`.
    let latest_tag = if !update::should_check(cached.as_ref(), util::now_ms()) {
        cached.and_then(|c| c.latest)
    } else {
        let url = ctx
            .env(UPDATE_URL_ENV)
            .filter(|url| is_permitted_download_url(url))
            .unwrap_or(DEFAULT_RELEASE_URL);
        update::fetch_latest(url)
    };

    let avail_check = match latest_tag {
        Some(tag) => {
            let clean = tag.trim().strip_prefix('v').unwrap_or(tag.trim());
            if update::is_newer(clean, current) {
                CheckResult::warning(
                    "updates.availability",
                    Category::Updates,
                    "CLI version currency",
                    format!("Update available: {current} -> {clean}."),
                )
                .with_evidence("current", current)
                .with_evidence("latest", clean)
                .with_remediation("Run `aid upgrade` to update.")
            } else {
                CheckResult::pass(
                    "updates.availability",
                    Category::Updates,
                    "CLI version currency",
                    format!("Up to date ({current})."),
                )
                .with_evidence("current", current)
                .with_evidence("latest", clean)
            }
        }
        None => CheckResult::warning(
            "updates.availability",
            Category::Updates,
            "CLI version currency",
            format!("Could not check latest release (current: {current})."),
        )
        .with_evidence("current", current),
    };
    results.push(avail_check);
    results
}
