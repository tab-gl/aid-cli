//! Named configuration profiles with isolated token storage.
//!
//! Profile definitions live in `<config_dir>/profiles.json`. The default
//! profile stores credentials at `<config_dir>/tokens.json` (preserving full
//! compatibility with v1 and v2.0). Each named profile `<name>` isolates its
//! credentials inside `<config_dir>/profiles/<name>/tokens.json` (mode `0700`
//! / `0600` on Unix).

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use serde::{Deserialize, Serialize};

use crate::config::{paths, storage};
use crate::error::{AidError, ErrorKind, Result};

pub const PROFILES_FILE: &str = "profiles.json";
pub const PROFILE_ENV: &str = "AIDC_PROFILE";
pub const DEFAULT_PROFILE_NAME: &str = "default";

static OVERRIDE_PROFILE: OnceLock<Mutex<Option<String>>> = OnceLock::new();

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProfileSettings {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub issuer: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub client_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub callback_port: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub scopes: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub request_timeout_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub callback_timeout_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub refresh_leeway_ms: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub channel: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProfileStore {
    #[serde(default)]
    pub active: Option<String>,
    #[serde(default)]
    pub profiles: BTreeMap<String, ProfileSettings>,
}

/// Set the process-wide profile override supplied by `--profile`.
pub fn set_override(name: Option<String>) {
    let slot = OVERRIDE_PROFILE.get_or_init(|| Mutex::new(None));
    if let Ok(mut guard) = slot.lock() {
        *guard = name.and_then(|v| {
            let trimmed = v.trim().to_string();
            if trimmed.is_empty() {
                None
            } else {
                Some(trimmed)
            }
        });
    }
}

/// Return the explicit CLI/env profile selection (`--profile` > `AIDC_PROFILE`).
pub fn explicit_selection() -> Option<String> {
    if let Some(slot) = OVERRIDE_PROFILE.get() {
        if let Ok(guard) = slot.lock() {
            if let Some(name) = guard.as_ref() {
                return Some(name.clone());
            }
        }
    }
    std::env::var(PROFILE_ENV)
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
}

/// Validate a named profile identifier (safe for path segments; disallows `default`).
pub fn validate_name(name: &str) -> Result<()> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return Err(AidError::with_kind(
            ErrorKind::ConfigInvalid,
            "Profile name cannot be empty.",
        ));
    }
    if trimmed.eq_ignore_ascii_case(DEFAULT_PROFILE_NAME) {
        return Err(AidError::with_kind(
            ErrorKind::ConfigInvalid,
            "The name `default` is reserved for the built-in default profile.",
        ));
    }
    if trimmed.len() > 64 || trimmed == "." || trimmed == ".." {
        return Err(AidError::with_kind(
            ErrorKind::ConfigInvalid,
            format!("Invalid profile name `{name}`."),
        ));
    }
    let mut chars = trimmed.chars();
    let first_ok = chars.next().is_some_and(|ch| ch.is_ascii_alphanumeric());
    let rest_ok = chars.all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '.' | '_' | '-'));
    if !first_ok || !rest_ok || trimmed.contains("..") {
        return Err(AidError::with_kind(
            ErrorKind::ConfigInvalid,
            format!(
                "Invalid profile name `{name}`. Use 1-64 ASCII letters, digits, '.', '_' or '-', starting with a letter or digit."
            ),
        ));
    }
    Ok(())
}

pub fn store_path(config_dir: &Path) -> PathBuf {
    config_dir.join(PROFILES_FILE)
}

pub fn profile_dir(config_dir: &Path, name: &str) -> PathBuf {
    config_dir.join("profiles").join(name)
}

pub fn tokens_file_for(config_dir: &Path, profile: Option<&str>) -> PathBuf {
    match profile {
        Some(name) if !name.is_empty() && name != DEFAULT_PROFILE_NAME => {
            profile_dir(config_dir, name).join("tokens.json")
        }
        _ => config_dir.join("tokens.json"),
    }
}

pub fn load_from(config_dir: &Path) -> Result<ProfileStore> {
    let path = store_path(config_dir);
    let Some(raw) = storage::read_to_string_checked(&path)? else {
        return Ok(ProfileStore::default());
    };
    serde_json::from_str::<ProfileStore>(&raw).map_err(|_| {
        AidError::with_kind(
            ErrorKind::InvalidJson,
            format!("{PROFILES_FILE} contains invalid JSON."),
        )
    })
}

pub fn load() -> Result<ProfileStore> {
    let dir = paths::config_dir()?;
    load_from(&dir)
}

pub fn save_to(config_dir: &Path, store: &ProfileStore) -> Result<()> {
    let value = serde_json::to_value(store)?;
    storage::write_json_atomic(
        &store_path(config_dir),
        &value,
        true,
        storage::PRIVATE_FILE_MODE,
    )
}

pub fn save(store: &ProfileStore) -> Result<()> {
    let dir = paths::config_dir()?;
    save_to(&dir, store)
}

/// Resolve the active named profile (`None` for the default profile) and its settings.
pub fn resolve_active() -> Result<(Option<String>, ProfileSettings)> {
    let dir = paths::config_dir()?;
    resolve_active_in(&dir)
}

pub fn resolve_active_in(config_dir: &Path) -> Result<(Option<String>, ProfileSettings)> {
    let explicit = explicit_selection();
    let store = load_from(config_dir)?;

    if let Some(name) = explicit {
        if name.eq_ignore_ascii_case(DEFAULT_PROFILE_NAME) {
            return Ok((None, ProfileSettings::default()));
        }
        validate_name(&name)?;
        let Some(settings) = store.profiles.get(&name).cloned() else {
            return Err(AidError::with_kind(
                ErrorKind::ConfigInvalid,
                format!(
                    "Unknown profile `{name}`. Create it with `aid config profile create {name}` or list profiles with `aid config profile list`."
                ),
            ));
        };
        return Ok((Some(name), settings));
    }

    if let Some(active) = store.active {
        if let Some(settings) = store.profiles.get(&active).cloned() {
            return Ok((Some(active), settings));
        }
    }

    Ok((None, ProfileSettings::default()))
}

/// Return the active named profile for display/diagnostics without failing on
/// missing directories (still returns `None` for the default profile).
pub fn active_name_best_effort(config_dir: &Path) -> Option<String> {
    if let Some(explicit) = explicit_selection() {
        if explicit.eq_ignore_ascii_case(DEFAULT_PROFILE_NAME) {
            return None;
        }
        return validate_name(&explicit).ok().map(|()| explicit);
    }
    let store = load_from(config_dir).ok()?;
    let active = store.active?;
    if store.profiles.contains_key(&active) && validate_name(&active).is_ok() {
        Some(active)
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_profile_names() {
        assert!(validate_name("staging").is_ok());
        assert!(validate_name("prod-us_1.a").is_ok());
        assert!(validate_name("").is_err());
        assert!(validate_name("default").is_err());
        assert!(validate_name("../escape").is_err());
        assert!(validate_name("a/b").is_err());
        assert!(validate_name("-leading").is_err());
        assert!(validate_name("a..b").is_err());
    }

    #[test]
    fn isolates_tokens_per_profile() {
        let base = Path::new("/cfg/aidc");
        assert_eq!(
            tokens_file_for(base, None),
            PathBuf::from("/cfg/aidc/tokens.json")
        );
        assert_eq!(
            tokens_file_for(base, Some("default")),
            PathBuf::from("/cfg/aidc/tokens.json")
        );
        assert_eq!(
            tokens_file_for(base, Some("staging")),
            PathBuf::from("/cfg/aidc/profiles/staging/tokens.json")
        );
    }
}
