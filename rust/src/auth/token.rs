//! Secure token persistence with cross-process locking.
//!
//! Port of `src/auth/tokens.js`. On-disk format, file mode (0600), directory
//! mode (0700), atomic replacement and the advisory lock file all match v1 so an
//! existing `tokens.json` written by the Node CLI keeps working.

use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::{Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::config::{paths, storage};
use crate::error::{AidError, ErrorKind, Result};
use crate::util;

const LOCK_WAIT: Duration = Duration::from_secs(30);
const LOCK_POLL: Duration = Duration::from_millis(50);
const INVALID_SESSION: &str = "Stored Ace ID session is invalid or unsafe. Run `aid login` again.";

/// Stored OAuth tokens.
///
/// Unknown fields written by another client are preserved through `extra`.
#[derive(Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
pub struct Tokens {
    pub access_token: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub refresh_token: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub id_token: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub token_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scope: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<i64>,
    /// Issuer this session was created for.
    ///
    /// v1 ignores (and preserves) this key; v2 uses it to refuse using a session
    /// that belongs to a different `AIDC_ISSUER` instead of silently sending the
    /// wrong token to the wrong service.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub issuer: Option<String>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl fmt::Debug for Tokens {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let extra_keys: Vec<&str> = self.extra.keys().map(String::as_str).collect();
        f.debug_struct("Tokens")
            .field("access_token", &"[REDACTED]")
            .field(
                "refresh_token",
                &self.refresh_token.as_ref().map(|_| "[REDACTED]"),
            )
            .field("id_token", &self.id_token.as_ref().map(|_| "[REDACTED]"))
            .field("token_type", &self.token_type)
            .field("scope", &self.scope)
            .field("expires_at", &self.expires_at)
            .field("issuer", &self.issuer)
            .field("extra_keys", &extra_keys)
            .finish()
    }
}

impl Tokens {
    pub fn new(access_token: impl Into<String>) -> Self {
        Self {
            access_token: access_token.into(),
            ..Default::default()
        }
    }

    /// True when this session may be used against `issuer`.
    ///
    /// Sessions written by v1 carry no issuer, so they are accepted (that keeps
    /// the shared store compatible); sessions written by v2 are pinned.
    pub fn belongs_to(&self, issuer: &str) -> bool {
        match &self.issuer {
            None => true,
            Some(stored) => stored.trim_end_matches('/') == issuer.trim_end_matches('/'),
        }
    }

    /// Validate and normalise, mirroring v1's `validateTokens`.
    pub fn validated(mut self) -> Result<Self> {
        let trimmed = self.access_token.trim().to_string();
        if trimmed.is_empty() {
            return Err(AidError::new("INVALID_TOKEN_DATA"));
        }
        self.access_token = trimmed;

        if let Some(expires_at) = self.expires_at {
            if expires_at <= 0 {
                return Err(AidError::new("INVALID_TOKEN_DATA"));
            }
        }
        Ok(self)
    }

    pub fn to_json(&self) -> Value {
        serde_json::to_value(self).unwrap_or(Value::Null)
    }

    /// Parse a token document, validating types the same way v1 does.
    pub fn from_json(value: &Value) -> Result<Self> {
        let object = value
            .as_object()
            .ok_or_else(|| AidError::new("INVALID_TOKEN_DATA"))?;
        for key in [
            "access_token",
            "refresh_token",
            "id_token",
            "token_type",
            "scope",
        ] {
            if let Some(field) = object.get(key) {
                if !field.is_string() {
                    return Err(AidError::new("INVALID_TOKEN_DATA"));
                }
            }
        }
        let mut normalized = object.clone();
        if let Some(expires_at) = object.get("expires_at") {
            match expires_at.as_i64() {
                Some(value) if value > 0 => {}
                Some(_) => {
                    return Err(AidError::with_kind(
                        ErrorKind::InvalidTokenData,
                        "INVALID_TOKEN_DATA",
                    ))
                }
                None => {
                    // Accept integral floats (e.g. 1.7e12) but reject fractions.
                    let number = expires_at
                        .as_f64()
                        .filter(|value| value.is_finite() && *value > 0.0 && value.fract() == 0.0)
                        .ok_or_else(|| {
                            AidError::with_kind(ErrorKind::InvalidTokenData, "INVALID_TOKEN_DATA")
                        })?;
                    if number >= i64::MAX as f64 {
                        return Err(AidError::with_kind(
                            ErrorKind::InvalidTokenData,
                            "INVALID_TOKEN_DATA",
                        ));
                    }
                    normalized.insert(
                        "expires_at".to_string(),
                        Value::Number(serde_json::Number::from(number as i64)),
                    );
                }
            }
        }

        let tokens: Tokens = serde_json::from_value(Value::Object(normalized))
            .map_err(|_| AidError::with_kind(ErrorKind::InvalidTokenData, "INVALID_TOKEN_DATA"))?;
        tokens.validated()
    }
}

fn tokens_path() -> Result<PathBuf> {
    paths::tokens_file()
}

/// Return the lock file path paired with a token file path.
pub fn lock_path_for(file: &Path) -> PathBuf {
    let mut name = file.as_os_str().to_os_string();
    name.push(".lock");
    PathBuf::from(name)
}

fn lock_path(file: &Path) -> PathBuf {
    lock_path_for(file)
}

/// Strictly read-only outcome of inspecting a token file on disk.
#[derive(Debug)]
pub enum TokenInspection {
    Missing,
    InvalidFileType,
    Unreadable(String),
    InvalidJson,
    InvalidData,
    Valid(Box<Tokens>),
}

/// Inspect a token file without creating directories, modifying permissions, or
/// refreshing tokens.
pub fn inspect_from(file: &Path) -> TokenInspection {
    let raw = match storage::read_to_string_checked(file) {
        Ok(Some(raw)) => raw,
        Ok(None) => return TokenInspection::Missing,
        Err(err) if err.message() == "INVALID_FILE_TYPE" => {
            return TokenInspection::InvalidFileType;
        }
        Err(err) => return TokenInspection::Unreadable(err.message().to_string()),
    };
    let value: Value = match serde_json::from_str(&raw) {
        Ok(value) => value,
        Err(_) => return TokenInspection::InvalidJson,
    };
    match Tokens::from_json(&value) {
        Ok(tokens) => TokenInspection::Valid(Box::new(tokens)),
        Err(_) => TokenInspection::InvalidData,
    }
}

/// Best-effort read-only check of whether an existing lock file is currently
/// held by another process. Never creates the lock file or follows symlinks.
pub fn is_lock_held(lock: &Path) -> Option<bool> {
    let meta = fs::symlink_metadata(lock).ok()?;
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        return None;
    }
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        options.write(true).share_mode(0x3);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW);
    }
    let file = options.open(lock).ok()?;
    match try_lock_exclusive(&file) {
        Ok(true) => Some(false),
        Ok(false) => Some(true),
        Err(_) => None,
    }
}

/// True when the token is missing, or expires within the refresh leeway.
pub fn is_expiring_soon(tokens: &Tokens, leeway_ms: i64) -> bool {
    match tokens.expires_at {
        None => true,
        Some(expires_at) => util::now_ms().saturating_add(leeway_ms) >= expires_at,
    }
}

/// Load tokens, returning `None` when the user is not signed in.
pub fn load() -> Result<Option<Tokens>> {
    load_from(&tokens_path()?)
}

pub fn load_from(file: &Path) -> Result<Option<Tokens>> {
    if let Some(dir) = file.parent() {
        storage::harden_dir(dir)?;
    }
    let raw = match storage::read_to_string_checked(file) {
        Ok(Some(raw)) => raw,
        Ok(None) => return Ok(None),
        Err(err) if err.kind() == ErrorKind::InvalidFileType => {
            return Err(AidError::with_kind(
                ErrorKind::InvalidFileType,
                INVALID_SESSION,
            ))
        }
        Err(err) => return Err(err),
    };
    let value: Value = match serde_json::from_str(&raw) {
        Ok(value) => value,
        Err(_) => {
            return Err(AidError::with_kind(
                ErrorKind::InvalidTokenData,
                INVALID_SESSION,
            ))
        }
    };
    match Tokens::from_json(&value) {
        Ok(tokens) => {
            storage::harden_file(file, storage::PRIVATE_FILE_MODE)?;
            Ok(Some(tokens))
        }
        Err(_) => Err(AidError::with_kind(
            ErrorKind::InvalidTokenData,
            INVALID_SESSION,
        )),
    }
}

/// Save tokens while holding the cross-process lock.
pub fn save(tokens: Tokens) -> Result<()> {
    with_token_lock(|| save_unlocked(tokens.clone()))
}

/// Save tokens assuming the caller already holds the lock.
pub fn save_unlocked(tokens: Tokens) -> Result<()> {
    let tokens = tokens.validated()?;
    let file = tokens_path()?;
    let dir = file
        .parent()
        .ok_or_else(|| AidError::new("Token path has no parent directory."))?
        .to_path_buf();
    storage::ensure_private_dir(&dir)?;
    storage::harden_dir(&dir)?;
    storage::write_json_atomic(&file, &tokens.to_json(), false, storage::PRIVATE_FILE_MODE)
}

/// Delete the stored session while holding the lock.
pub fn clear() -> Result<()> {
    with_token_lock(clear_unlocked)
}

/// Delete the stored session assuming the caller already holds the lock.
pub fn clear_unlocked() -> Result<()> {
    let file = tokens_path()?;
    match fs::remove_file(&file) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err.into()),
    }
}

/// Clear the session only when it still holds `expected_access_token`.
///
/// Prevents a 401 from a stale request deleting a session another process has
/// already refreshed.
pub fn clear_if_access_token(expected: &str) -> Result<bool> {
    with_token_lock(|| {
        let current = load()?;
        match current {
            Some(tokens) if util::constant_time_eq(&tokens.access_token, expected) => {
                clear_unlocked()?;
                Ok(true)
            }
            _ => Ok(false),
        }
    })
}

/// Run `callback` while holding the exclusive session lock.
///
/// The lock is an OS file lock (`flock` on Unix, `LockFileEx` on Windows). The
/// kernel releases it when the holder exits, even if the holder is killed, so no
/// PID or age heuristic is needed. The lock file is kept in place: deleting it
/// while other processes may be waiting on it is what made the old
/// create-and-delete scheme racy.
pub fn with_token_lock<T>(callback: impl FnOnce() -> Result<T>) -> Result<T> {
    let file = tokens_path()?;
    let dir = file
        .parent()
        .ok_or_else(|| AidError::new("Token path has no parent directory."))?
        .to_path_buf();
    storage::ensure_private_dir(&dir)?;
    storage::harden_dir(&dir)?;
    let _guard = acquire_lock(&lock_path(&file))?;
    callback()
}

/// Holds the session lock until dropped.
struct LockGuard {
    _file: fs::File,
}

fn acquire_lock(lock: &Path) -> Result<LockGuard> {
    let started = Instant::now();
    loop {
        let file = open_lock_file(lock)?;
        if try_lock_exclusive(&file)? {
            record_owner(&file);
            return Ok(LockGuard { _file: file });
        }
        if started.elapsed() >= LOCK_WAIT {
            return Err(AidError::with_kind(
                ErrorKind::LockTimeout,
                "Timed out waiting for the Ace ID session lock held by another aid process.",
            ));
        }
        std::thread::sleep(LOCK_POLL);
    }
}

fn open_lock_file(lock: &Path) -> std::io::Result<fs::File> {
    #[cfg(not(unix))]
    {
        if let Ok(meta) = fs::symlink_metadata(lock) {
            if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidInput,
                    "session lock path is a symlink or not a regular file",
                ));
            }
        }
    }
    let mut options = OpenOptions::new();
    options.read(true).write(true).create(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options
            .mode(storage::PRIVATE_FILE_MODE)
            .custom_flags(libc::O_NOFOLLOW);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        // FILE_SHARE_READ | FILE_SHARE_WRITE. Deliberately omit
        // FILE_SHARE_DELETE so the persistent lock path cannot be replaced
        // while another process holds a lock on the open file.
        options.share_mode(0x3);
    }
    let file = options.open(lock)?;
    if !file.metadata()?.file_type().is_file() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "session lock path is not a regular file",
        ));
    }
    Ok(file)
}

/// Record the owner PID for diagnostics. Best effort: ownership is the OS lock.
fn record_owner(file: &fs::File) {
    let payload = format!(
        "{{\"pid\":{},\"created_at\":{}}}",
        std::process::id(),
        util::now_ms()
    );
    let _ = file.set_len(0);
    let mut writer: &fs::File = file;
    let _ = writer.seek(SeekFrom::Start(0));
    let _ = writer.write_all(payload.as_bytes());
    let _ = file.sync_all();
}

/// Try to take the exclusive lock without blocking. `Ok(false)` means another
/// process holds it.
#[cfg(unix)]
fn try_lock_exclusive(file: &fs::File) -> std::io::Result<bool> {
    use std::os::unix::io::AsRawFd;

    loop {
        // SAFETY: `fd` is a valid open descriptor owned by `file` for this call.
        let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        if rc == 0 {
            return Ok(true);
        }
        let err = std::io::Error::last_os_error();
        match err.kind() {
            std::io::ErrorKind::WouldBlock => return Ok(false),
            std::io::ErrorKind::Interrupted => continue,
            _ => return Err(err),
        }
    }
}

#[cfg(windows)]
fn try_lock_exclusive(file: &fs::File) -> std::io::Result<bool> {
    use std::os::windows::io::AsRawHandle;

    #[repr(C)]
    struct Overlapped {
        internal: usize,
        internal_high: usize,
        offset: u32,
        offset_high: u32,
        h_event: *mut std::ffi::c_void,
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn LockFileEx(
            file: *mut std::ffi::c_void,
            flags: u32,
            reserved: u32,
            bytes_low: u32,
            bytes_high: u32,
            overlapped: *mut Overlapped,
        ) -> i32;
    }
    const LOCKFILE_FAIL_IMMEDIATELY: u32 = 0x1;
    const LOCKFILE_EXCLUSIVE_LOCK: u32 = 0x2;
    const ERROR_LOCK_VIOLATION: i32 = 33;

    let mut overlapped = Overlapped {
        internal: 0,
        internal_high: 0,
        offset: 0,
        offset_high: 0,
        h_event: std::ptr::null_mut(),
    };
    // SAFETY: the handle is valid for this call and `overlapped` outlives it.
    let ok = unsafe {
        LockFileEx(
            file.as_raw_handle(),
            LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY,
            0,
            1,
            0,
            &mut overlapped,
        )
    };
    if ok != 0 {
        return Ok(true);
    }
    let err = std::io::Error::last_os_error();
    if err.raw_os_error() == Some(ERROR_LOCK_VIOLATION) {
        Ok(false)
    } else {
        Err(err)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_missing_access_token() {
        let value = serde_json::json!({});
        assert!(Tokens::from_json(&value).is_err());
        let value = serde_json::json!({"access_token": "   "});
        assert!(Tokens::from_json(&value).is_err());
    }

    #[test]
    fn rejects_wrong_field_types() {
        let value = serde_json::json!({"access_token": "a", "refresh_token": 5});
        assert!(Tokens::from_json(&value).is_err());
        let value = serde_json::json!({"access_token": "a", "expires_at": "soon"});
        assert!(Tokens::from_json(&value).is_err());
        let value = serde_json::json!({"access_token": "a", "expires_at": -1});
        assert!(Tokens::from_json(&value).is_err());
    }

    #[test]
    fn accepts_and_trims_valid_documents() {
        let value = serde_json::json!({
            "access_token": "  token  ",
            "refresh_token": "refresh",
            "expires_at": 1_900_000_000_000i64
        });
        let tokens = Tokens::from_json(&value).unwrap();
        assert_eq!(tokens.access_token, "token");
        assert_eq!(tokens.refresh_token.as_deref(), Some("refresh"));
    }

    #[test]
    fn sessions_are_pinned_to_their_issuer() {
        let mut tokens = Tokens::new("a");
        assert!(
            tokens.belongs_to("https://identity.ace-base.cc"),
            "v1 sessions have no issuer"
        );
        tokens.issuer = Some("https://other.example".to_string());
        assert!(!tokens.belongs_to("https://identity.ace-base.cc"));
        assert!(tokens.belongs_to("https://other.example/"));
    }

    #[test]
    fn issuer_field_must_be_a_string() {
        let value = serde_json::json!({"access_token": "a", "issuer": 5});
        assert!(Tokens::from_json(&value).is_err());
    }

    #[test]
    fn unknown_fields_are_preserved() {
        let value = serde_json::json!({"access_token": "a", "custom": "keep-me"});
        let tokens = Tokens::from_json(&value).unwrap();
        assert_eq!(tokens.extra.get("custom").unwrap(), "keep-me");
    }

    #[test]
    fn expiry_uses_leeway() {
        let now = util::now_ms();
        let mut tokens = Tokens::new("a");
        assert!(
            is_expiring_soon(&tokens, 60_000),
            "missing expiry counts as expiring"
        );
        tokens.expires_at = Some(now + 120_000);
        assert!(!is_expiring_soon(&tokens, 60_000));
        tokens.expires_at = Some(now + 30_000);
        assert!(is_expiring_soon(&tokens, 60_000));
    }

    fn lock_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("ace-lock-{tag}-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn a_second_locker_is_refused_until_the_first_releases() {
        let dir = lock_dir("exclusive");
        let lock = dir.join("tokens.json.lock");
        let first = open_lock_file(&lock).unwrap();
        assert!(try_lock_exclusive(&first).unwrap());

        let second = open_lock_file(&lock).unwrap();
        assert!(
            !try_lock_exclusive(&second).unwrap(),
            "lock must be exclusive"
        );

        drop(first);
        assert!(
            try_lock_exclusive(&second).unwrap(),
            "lock is free after release"
        );
        fs::remove_dir_all(&dir).ok();
    }

    #[cfg(windows)]
    #[test]
    fn windows_lock_file_cannot_be_deleted_while_open() {
        let dir = lock_dir("windows-delete-sharing");
        let lock = dir.join("tokens.json.lock");
        let file = open_lock_file(&lock).unwrap();
        assert!(try_lock_exclusive(&file).unwrap());

        assert!(
            fs::remove_file(&lock).is_err(),
            "an open lock file must not be replaceable while its handle is held"
        );

        drop(file);
        fs::remove_file(&lock).unwrap();
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn the_lock_file_is_kept_after_release() {
        let dir = lock_dir("persistent");
        let lock = dir.join("tokens.json.lock");
        let guard = acquire_lock(&lock).unwrap();
        assert!(lock.exists(), "the lock file exists while held");
        drop(guard);
        assert!(lock.exists(), "the lock file remains after release");
        let next = acquire_lock(&lock).expect("the persistent lock file is reusable");
        drop(next);
        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn debug_redacts_token_values() {
        let mut tokens = Tokens::new("secret-access-value");
        tokens.refresh_token = Some("secret-refresh-value".to_string());
        tokens.id_token = Some("secret-id-value".to_string());
        let rendered = format!("{tokens:?}");
        assert!(!rendered.contains("secret-access-value"));
        assert!(!rendered.contains("secret-refresh-value"));
        assert!(!rendered.contains("secret-id-value"));
        assert!(rendered.contains("[REDACTED]"));
    }

    #[test]
    fn accepts_integral_float_expires_at_and_saturates_leeway() {
        let value = serde_json::json!({
            "access_token": "tok",
            "expires_at": 1.7e12
        });
        let tokens = Tokens::from_json(&value).unwrap();
        assert_eq!(tokens.expires_at, Some(1_700_000_000_000));
        assert!(is_expiring_soon(&tokens, i64::MAX));
    }

    #[cfg(unix)]
    #[test]
    fn symlinked_lock_file_is_refused() {
        let dir = lock_dir("symlink");
        let target = dir.join("victim");
        fs::write(&target, "keep").unwrap();
        let lock = dir.join("tokens.json.lock");
        let _ = fs::remove_file(&lock);
        std::os::unix::fs::symlink(&target, &lock).unwrap();
        assert!(open_lock_file(&lock).is_err());
        assert_eq!(fs::read_to_string(&target).unwrap(), "keep");
        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_leftover_lock_file_from_a_dead_process_is_free() {
        // No holder means the lock is free, whatever PID the file records.
        let dir = lock_dir("leftover");
        let lock = dir.join("tokens.json.lock");
        fs::write(&lock, r#"{"pid":2147483647,"created_at":0}"#).unwrap();
        let guard = acquire_lock(&lock).expect("free without a stale-lock wait");
        drop(guard);
        fs::remove_dir_all(&dir).ok();
    }
}
