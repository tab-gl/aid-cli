//! C ABI surface consumed by the Zig shell.
//!
//! Contract rules:
//! * Plain types only: `char*` (NUL-terminated UTF-8), `int32_t`, pointers.
//! * Every function returns an `int32_t` status: 0 = OK, 1 = operation failed.
//!   `out_json` carries a machine-readable result on both paths:
//!   `{"ok":true,...}` on success, the AidError `to_json()` payload
//!   (`{"error":...,"code":...,"kind":...}`) on failure.
//! * Strings returned through `out_json` are allocated by this library and
//!   MUST be released with [`aid_free`]. Passing a NULL out pointer skips it.
//! * No terminal output happens inside the ABI; the shell owns all UI.
//!
//! This module is NEW wrapper code around existing core functions — no core
//! logic was modified for the split.

use std::ffi::{c_char, CStr, CString};
use std::io::IsTerminal;

use crate::auth::oauth::{exchange_code, merge_tokens, open_browser, CallbackServer};
use crate::auth::pkce::{challenge_for, generate_state, generate_verifier};
use crate::auth::token::{self, TokenInspection};
use crate::config::Config;
use crate::error::AidError;
use crate::http::is_permitted_download_url;
use crate::update;

const OK: i32 = 0;
const FAIL: i32 = 1;

/// Copy a C string into a Rust String; NULL and empty both become "".
unsafe fn str_in(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    CStr::from_ptr(ptr).to_string_lossy().into_owned()
}

/// Serialise `value` and hand it to the caller through `out_json`.
unsafe fn str_out(out_json: *mut *mut c_char, value: &serde_json::Value) -> i32 {
    if out_json.is_null() {
        return OK;
    }
    let text = match serde_json::to_string(value) {
        Ok(text) => text,
        Err(_) => "{}".to_string(),
    };
    match CString::new(text) {
        Ok(c) => {
            *out_json = c.into_raw();
            OK
        }
        Err(_) => FAIL,
    }
}

fn error_json(err: &AidError) -> serde_json::Value {
    let mut object = err.details().to_json();
    // Normalise to a {"ok":false, ...} envelope so shell callers branch on one key.
    if let serde_json::Value::Object(map) = &mut object {
        map.insert("ok".to_string(), serde_json::Value::Bool(false));
    }
    object
}

/// Phase 1 of the login flow (`aid login`): generate PKCE material and build
/// the authorize URL. No network I/O and no listener here — the loopback
/// callback server is bound by [`aid_login`] in phase 2, after the shell has
/// printed the URL and its spinner. Core owns all PKCE crypto; the shell
/// never sees token material.
#[no_mangle]
/// # Safety
///
/// out_json must be NULL or a valid writable pointer to a `*mut c_char` slot; on success the slot receives a core-allocated C string that must be released with `aid_free`.
pub unsafe extern "C" fn aid_login_prepare(out_json: *mut *mut c_char) -> i32 {
    match login_prepare_inner() {
        Ok(value) => unsafe { str_out(out_json, &value) },
        Err(err) => unsafe { str_out(out_json, &error_json(&err)) },
    }
}

fn login_prepare_inner() -> Result<serde_json::Value, AidError> {
    let config = Config::from_env()?;
    let verifier = generate_verifier()?;
    let challenge = challenge_for(&verifier);
    let state = generate_state()?;
    let authorize_url = crate::auth::oauth::authorize_url(&config, &state, &challenge)?;
    Ok(serde_json::json!({
        "ok": true,
        "issuer": config.issuer,
        "authorize_url": authorize_url,
        "verifier": verifier,
        "state": state,
    }))
}

/// Run the full Authorization Code + PKCE browser flow and store the session.
///
/// All configuration comes from the environment / active profile exactly like
/// `aid login`. No terminal output; the shell prints its own UX before and
/// after this call. On failure the authorize URL is still returned when known
/// so the shell can show it for manual opening.
///
/// `authorize_url`/`verifier`/`state` come from [`aid_login_prepare`] (phase 1)
/// so the shell can display the URL while phase 2 blocks on the browser. When
/// all three are NULL/empty, phase 1 runs internally (single-call usage).
#[no_mangle]
/// # Safety
///
/// authorize_url, verifier and state must each be NULL or a valid NUL-terminated UTF-8 string; out_json must be NULL or a valid writable pointer to a `*mut c_char` slot (released with `aid_free`).
pub unsafe extern "C" fn aid_login(
    authorize_url: *const c_char,
    verifier: *const c_char,
    state: *const c_char,
    out_json: *mut *mut c_char,
) -> i32 {
    let url_in = unsafe { &str_in(authorize_url) };
    let verifier_in = unsafe { &str_in(verifier) };
    let state_in = unsafe { &str_in(state) };
    let result = std::panic::catch_unwind(move || login_inner(url_in, verifier_in, state_in));
    unsafe {
        match result {
            Ok(Ok(value)) => str_out(out_json, &value),
            Ok(Err(err)) => {
                let payload = error_json(&err);
                str_out(out_json, &payload)
            }
            Err(_) => {
                let payload = serde_json::json!({
                    "ok": false,
                    "error": "Internal error during login.",
                    "code": "AID_INTERNAL",
                });
                str_out(out_json, &payload)
            }
        }
    }
}

fn login_inner(authorize_url_in: &str, verifier_in: &str, state_in: &str) -> Result<serde_json::Value, AidError> {
    let config = Config::from_env()?;

    let prepared = !verifier_in.is_empty() && !state_in.is_empty();
    let (verifier, authorize_url, state) = if prepared {
        (
            verifier_in.to_string(),
            authorize_url_in.to_string(),
            state_in.to_string(),
        )
    } else {
        let verifier = generate_verifier()?;
        let challenge = challenge_for(&verifier);
        let state = generate_state()?;
        let url = crate::auth::oauth::authorize_url(&config, &state, &challenge)?;
        (verifier, url, state)
    };

    // Bind the loopback listener before opening the browser so the browser
    // cannot arrive before the CLI is listening.
    let callback = CallbackServer::bind(&config)?;
    let _ = open_browser(&authorize_url);

    let code = callback.wait_for_code(&config, &state)?;
    let response = exchange_code(&config, &code, &verifier)?;
    let tokens = merge_tokens(None, &response, &config.issuer);
    token::save(tokens)?;

    Ok(serde_json::json!({
        "ok": true,
        "issuer": config.issuer,
        "authorize_url": authorize_url,
    }))
}

/// Delete the stored session (`aid logout`). Idempotent.
#[no_mangle]
/// # Safety
///
/// out_json must be NULL or a valid writable pointer to a `*mut c_char` slot (released with `aid_free`).
pub unsafe extern "C" fn aid_logout(out_json: *mut *mut c_char) -> i32 {
    match token::clear() {
        Ok(()) => unsafe { str_out(out_json, &serde_json::json!({ "ok": true })) },
        Err(err) => unsafe { str_out(out_json, &error_json(&err)) },
    }
}

/// Fetch `/me` and return the normalised account payload (`aid whoami --json`).
#[no_mangle]
/// # Safety
///
/// out_json must be NULL or a valid writable pointer to a `*mut c_char` slot (released with `aid_free`).
pub unsafe extern "C" fn aid_me(out_json: *mut *mut c_char) -> i32 {
    match me_inner() {
        Ok(value) => unsafe { str_out(out_json, &value) },
        Err(err) => unsafe { str_out(out_json, &error_json(&err)) },
    }
}

fn me_inner() -> Result<serde_json::Value, AidError> {
    let config = Config::from_env()?;
    let user = crate::api::api_get_json(&config, "/me")?;
    if !user.is_object() {
        return Err(AidError::new(
            "The identity endpoint returned an unexpected account response.",
        ));
    }
    let first_string = |keys: &[&str]| -> Option<String> {
        keys.iter().find_map(|key| {
            user.get(*key)
                .and_then(serde_json::Value::as_str)
                .map(str::to_string)
        })
    };
    let mut result = serde_json::Map::new();
    if let Some(name) = first_string(&["name", "preferred_username", "email", "sub"]) {
        result.insert("name".to_string(), serde_json::Value::String(name));
    }
    if let Some(email) = user.get("email").and_then(|v| v.as_str()) {
        result.insert("email".to_string(), serde_json::Value::String(email.to_string()));
    }
    if let Some(sub) = user.get("sub").and_then(|v| v.as_str()) {
        result.insert("sub".to_string(), serde_json::Value::String(sub.to_string()));
    }
    Ok(serde_json::Value::Object(result))
}

/// Force a token refresh using the stored refresh token.
#[no_mangle]
/// # Safety
///
/// out_json must be NULL or a valid writable pointer to a `*mut c_char` slot (released with `aid_free`).
pub unsafe extern "C" fn aid_refresh(out_json: *mut *mut c_char) -> i32 {
    match refresh_inner() {
        Ok(value) => unsafe { str_out(out_json, &value) },
        Err(err) => unsafe { str_out(out_json, &error_json(&err)) },
    }
}

fn refresh_inner() -> Result<serde_json::Value, AidError> {
    let config = Config::from_env()?;
    let access = crate::auth::refresh::get_valid_access_token(&config)?;
    Ok(serde_json::json!({ "ok": true, "access_token_ready": !access.is_empty() }))
}

/// Perform an authenticated API call.
///
/// `method` is GET/POST/PUT/PATCH/DELETE; `path` is the API path
/// (e.g. "/apps"); `body_json` may be NULL. The decoded JSON response is
/// returned through `out_json` when the HTTP status is 2xx.
/// Perform an authenticated API request.
///
/// Envelope design (v2, supersedes the api_json-only variant):
/// * Transport/refresh/401 failures (the `api_fetch` error path) produce a
///   failure envelope (`{"ok":false,"error":{...}}`).
/// * A completed HTTP response — including 4xx/5xx — produces
///   `{"ok":true,"status":<code>,"body_json":<value|null>,"body_text":<string|null>,"error_detail":<string|null>}`
///   so the shell can reproduce `api_json` semantics *and* the custom 404
///   handling of `apps delete` / `clients delete`.
#[no_mangle]
/// # Safety
///
/// method, path and body_json must each be NULL or a valid NUL-terminated UTF-8 string; out_json must be NULL or a valid writable pointer to a `*mut c_char` slot (released with `aid_free`).
pub unsafe extern "C" fn aid_api_call(
    method: *const c_char,
    path: *const c_char,
    body_json: *const c_char,
    out_json: *mut *mut c_char,
) -> i32 {
    match api_call_inner(unsafe { &str_in(method) }, unsafe { &str_in(path) }, unsafe {
        &str_in(body_json)
    }) {
        Ok(value) => unsafe { str_out(out_json, &value) },
        Err(err) => unsafe { str_out(out_json, &error_json(&err)) },
    }
}

fn api_call_inner(method: &str, path: &str, body_json: &str) -> Result<serde_json::Value, AidError> {
    // Read-only diagnostic probes (`PROBE:GET` convention, used by `aid doctor`).
    if let Some(verb) = method.strip_prefix("PROBE:") {
        return probe_call_inner(verb, path);
    }
    use crate::api::client::{api_fetch, ApiResponse, Method};
    let config = Config::from_env()?;
    // `Method` is the crate enum consumed by api_fetch (no PUT variant —
    // the API surface is GET/POST/PATCH/DELETE).
    let verb = match method.to_ascii_uppercase().as_str() {
        "GET" => Method::Get,
        "POST" => Method::Post,
        "PATCH" => Method::Patch,
        "DELETE" => Method::Delete,
        other => {
            return Err(AidError::new(format!(
                "Unsupported API method: {other}."
            )))
        }
    };
    let body: Option<serde_json::Value> = if body_json.trim().is_empty() {
        None
    } else {
        Some(serde_json::from_str(body_json).map_err(|_| {
            AidError::new("The request body must be a JSON document.")
        })?)
    };
    let response: ApiResponse = api_fetch(&config, path, verb, body.as_ref())?;
    let body_json: Option<serde_json::Value> =
        serde_json::from_slice(&response.body).ok();
    let body_text = String::from_utf8(response.body.clone()).ok();
    Ok(serde_json::json!({
        "ok": true,
        "status": response.status,
        "body_json": body_json,
        "body_text": body_text,
        "error_detail": if response.is_success() {
            None
        } else {
            Some(response.error_detail())
        },
    }))
}

/// Read-only diagnostic probes used by `aid doctor` (`PROBE:` convention).
///
/// Deliberately different from [`api_fetch`]:
/// * never refreshes a stored token and never clears one on 401 (doctor is
///   strictly read-only),
/// * absolute `http(s)://` URLs are probed unauthenticated (issuer discovery,
///   release lookup); API-relative paths get a Bearer header only when a
///   locally valid, non-expired token exists,
/// * transport failures return `{"ok":false,"probe_error":...,"message":...}`
///   with status FAIL so the shell can render the exact doctor check text.
///
/// Method forms:
/// * `PROBE:GET` — issuer discovery / authenticated /me probe: no redirects,
///   256 KiB body limit, 5 s deadline, `accept: application/json`.
/// * `PROBE:GET:FETCH` — release lookup (update::fetch_latest parity):
///   `user-agent: aid-cli/<version>`, `accept: application/vnd.github+json`,
///   follows up to 3 redirects, 2 s deadline, default body limit.
fn probe_call_inner(verb: &str, path: &str) -> Result<serde_json::Value, AidError> {
    use crate::http::{HttpError, Request};
    use crate::util;
    use std::time::Duration;

    let fetch_mode = verb.to_ascii_uppercase().ends_with(":FETCH");
    let verb = verb.trim_end_matches(":FETCH");
    if !verb.eq_ignore_ascii_case("GET") {
        return Err(AidError::new("Probe supports GET only."));
    }
    let config = Config::from_env()?;
    let timeout = if fetch_mode {
        Duration::from_secs(2)
    } else {
        config.request_timeout.min(Duration::from_secs(5))
    };
    let trimmed = path.trim();
    let absolute = trimmed.starts_with("http://") || trimmed.starts_with("https://");
    let url: String = if absolute {
        trimmed.to_string()
    } else {
        crate::api::url::resolve_api_url(&config, trimmed)?
    };

    let mut request = Request::new("GET", &url, timeout);
    if fetch_mode {
        request = request
            .header("accept", "application/vnd.github+json")
            .header("user-agent", format!("aid-cli/{}", env!("CARGO_PKG_VERSION")))
            .follow_redirects(3);
    } else {
        request = request.header("accept", "application/json");
        request.body_limit = 256 * 1024;
    }
    if !absolute {
        // Bearer only when a locally valid, non-expired token exists; probe
        // never refreshes and never writes.
        if let Ok(Some(tokens)) = crate::auth::token::load() {
            let fresh = tokens
                .expires_at
                .is_none_or(|expires_at| expires_at > util::now_ms());
            if fresh {
                request = request.header("authorization", format!("Bearer {}", tokens.access_token));
            }
        }
    }

    match request.send() {
        Ok(response) => {
            let status = response.status;
            let body_json: Option<serde_json::Value> =
                serde_json::from_slice(&response.body).ok();
            let body_text = String::from_utf8(response.body.clone()).ok();
            let error_detail = if (200..300).contains(&status) {
                None
            } else {
                Some(crate::api::client::ApiResponse::from(response).error_detail())
            };
            Ok(serde_json::json!({
                "ok": true,
                "status": status,
                "body_json": body_json,
                "body_text": body_text,
                "error_detail": error_detail,
            }))
        }
        Err(err) => {
            let (kind, message) = match &err {
                HttpError::Timeout => ("timeout", err.to_string()),
                HttpError::Redirect(_) => ("redirect", err.to_string()),
                HttpError::BodyTooLarge(_) => ("body_too_large", err.to_string()),
                HttpError::Transport(_) => ("transport", err.to_string()),
            };
            Ok(serde_json::json!({
                "ok": false,
                "probe_error": kind,
                "message": message,
            }))
        }
    }
}

/// Read-only inspection of the stored session (never touches the network,
/// never writes). Mirrors what `aid doctor` reports about the session.
#[no_mangle]
/// # Safety
///
/// out_json must be NULL or a valid writable pointer to a `*mut c_char` slot (released with `aid_free`).
pub unsafe extern "C" fn aid_token_status(out_json: *mut *mut c_char) -> i32 {
    match token_status_inner() {
        Ok(value) => unsafe { str_out(out_json, &value) },
        Err(err) => unsafe { str_out(out_json, &error_json(&err)) },
    }
}

fn token_status_inner() -> Result<serde_json::Value, AidError> {
    let file = crate::config::paths::tokens_file()?;
    let state = match token::inspect_from(&file) {
        TokenInspection::Missing => "missing",
        TokenInspection::InvalidFileType => "invalid_file_type",
        TokenInspection::Unreadable(_) => "unreadable",
        TokenInspection::InvalidJson => "invalid_json",
        TokenInspection::InvalidData => "invalid_data",
        TokenInspection::Valid(_) => "valid",
    };
    let mut payload = serde_json::json!({ "ok": true, "state": state, "path": file.display().to_string() });
    if let TokenInspection::Valid(tokens) = token::inspect_from(&file) {
        let now = crate::util::now_ms();
        let object = payload.as_object_mut().expect("json object");
        object.insert(
            "has_refresh_token".to_string(),
            serde_json::Value::Bool(tokens.refresh_token.is_some()),
        );
        object.insert(
            "has_id_token".to_string(),
            serde_json::Value::Bool(tokens.id_token.is_some()),
        );
        object.insert(
            "issuer".to_string(),
            tokens
                .issuer
                .map(serde_json::Value::String)
                .unwrap_or(serde_json::Value::String("(unpinned legacy v1)".to_string())),
        );
        if let Some(expires_at) = tokens.expires_at {
            object.insert(
                "expires_at".to_string(),
                serde_json::Value::Number(serde_json::Number::from(expires_at)),
            );
            object.insert(
                "expired".to_string(),
                serde_json::Value::Bool(expires_at <= now),
            );
        }
    }
    Ok(payload)
}

/// Run the update check (network + local cache) and return the notice, if any.
///
/// Respects `AIDC_NO_UPDATE_CHECK`, `CI`, and the permitted-update-URL rules
/// exactly like `update::maybe_notify`, but returns JSON instead of printing.
#[no_mangle]
/// # Safety
///
/// current_version must be NULL or a valid NUL-terminated UTF-8 string; out_json must be NULL or a valid writable pointer to a `*mut c_char` slot (released with `aid_free`).
pub unsafe extern "C" fn aid_update_check(
    current_version: *const c_char,
    out_json: *mut *mut c_char,
) -> i32 {
    let current = unsafe { str_in(current_version) };
    match update_check_inner(&current) {
        Ok(value) => unsafe { str_out(out_json, &value) },
        Err(err) => unsafe { str_out(out_json, &error_json(&err)) },
    }
}

fn update_check_inner(current: &str) -> Result<serde_json::Value, AidError> {
    if std::env::var_os(update::DISABLE_ENV).is_some() || std::env::var_os("CI").is_some() {
        return Ok(serde_json::json!({ "ok": true, "checked": false, "reason": "disabled" }));
    }
    if !std::io::stderr().is_terminal() {
        return Ok(serde_json::json!({ "ok": true, "checked": false, "reason": "non_tty" }));
    }
    let dir = crate::config::paths::config_dir()?;
    let url = std::env::var(update::UPDATE_URL_ENV)
        .ok()
        .filter(|url| is_permitted_download_url(url))
        .unwrap_or_else(|| update::DEFAULT_RELEASE_URL.to_string());

    let cache_path = dir.join(update::CACHE_FILE);
    let cache = update::read_cache(&cache_path);
    let now = crate::util::now_ms();
    if !update::should_check(cache.as_ref(), now) {
        return Ok(serde_json::json!({ "ok": true, "checked": false, "reason": "fresh_cache" }));
    }

    let latest = update::fetch_latest(&url);
    let message = update::refresh_and_notice(
        &cache_path,
        now,
        current,
        || latest.clone(),
    );
    Ok(serde_json::json!({
        "ok": true,
        "checked": true,
        "latest": latest,
        "message": message,
    }))
}

/// Release a string returned by this library.
///
/// # Safety
/// `ptr` must be a pointer previously handed out through an `out_json`
/// parameter (or NULL, which is a no-op).
#[no_mangle]
/// # Safety
///
/// ptr must be a pointer previously returned by this library (core-allocated C string) that has not already been freed; anything else is undefined behaviour.
pub unsafe extern "C" fn aid_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }
}
