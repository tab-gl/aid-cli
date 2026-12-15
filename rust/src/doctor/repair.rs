//! Explicitly registered, safe, reversible local repairs for `aid doctor --fix`.
//!
//! Safety guarantees:
//! * Every repair refuses symlinks.
//! * No repair deletes `tokens.json`, `tokens.json.lock`, or `.aid.json`.
//! * No repair resets authentication, modifies remote state, or touches the network.

use std::fs;
use std::path::Path;

use crate::config::project_config::CONFIG_FILE;
use crate::config::storage::{PRIVATE_DIR_MODE, PRIVATE_FILE_MODE};
use crate::doctor::{DoctorContext, PlannedRepair, RepairResult};

pub const FIX_TOKEN_PERMISSIONS: &str = "auth.fix_token_permissions";
pub const FIX_LOCK_PERMISSIONS: &str = "auth.fix_lock_permissions";
pub const FIX_CONFIG_DIR_PERMISSIONS: &str = "filesystem.fix_config_dir_permissions";
pub const FIX_PROJECT_CONFIG_PERMISSIONS: &str = "filesystem.fix_project_config_permissions";
pub const CLEAN_STALE_TEMP_FILES: &str = "filesystem.clean_stale_temp_files";
pub const CLEAR_CORRUPT_UPDATE_CACHE: &str = "updates.clear_corrupt_cache";

/// Describe what applying `repair_id` would change without modifying any files.
pub fn plan(ctx: &DoctorContext, repair_id: &str, check_id: &str) -> PlannedRepair {
    let (target, action, summary) = match repair_id {
        FIX_TOKEN_PERMISSIONS => match ctx.tokens_file() {
            Some(path) => (
                path.display().to_string(),
                "chmod 0600".to_string(),
                format!(
                    "Restrict token file permissions on {} to 0600.",
                    path.display()
                ),
            ),
            None => (
                "(unavailable)".to_string(),
                "chmod 0600".to_string(),
                "Restrict token file permissions (config dir unavailable).".to_string(),
            ),
        },
        FIX_LOCK_PERMISSIONS => match ctx.tokens_file() {
            Some(path) => {
                let lock = crate::auth::token::lock_path_for(&path);
                (
                    lock.display().to_string(),
                    "chmod 0600".to_string(),
                    format!(
                        "Restrict session lock permissions on {} to 0600.",
                        lock.display()
                    ),
                )
            }
            None => (
                "(unavailable)".to_string(),
                "chmod 0600".to_string(),
                "Restrict session lock permissions (config dir unavailable).".to_string(),
            ),
        },
        FIX_CONFIG_DIR_PERMISSIONS => match &ctx.config_dir {
            Ok(dir) => (
                dir.display().to_string(),
                "chmod 0700".to_string(),
                format!(
                    "Restrict configuration directory permissions on {} to 0700.",
                    dir.display()
                ),
            ),
            Err(err) => (
                "(unavailable)".to_string(),
                "chmod 0700".to_string(),
                format!("Restrict configuration directory permissions ({err})."),
            ),
        },
        FIX_PROJECT_CONFIG_PERMISSIONS => {
            let path = ctx.cwd.join(CONFIG_FILE);
            (
                path.display().to_string(),
                "chmod 0600".to_string(),
                format!(
                    "Restrict {CONFIG_FILE} permissions on {} to 0600.",
                    path.display()
                ),
            )
        }
        CLEAN_STALE_TEMP_FILES => match &ctx.config_dir {
            Ok(dir) => {
                let names = list_temp_files(dir);
                let detail = if names.is_empty() {
                    "No regular *.tmp files to remove.".to_string()
                } else {
                    format!(
                        "Delete {} leftover *.tmp file(s): {}",
                        names.len(),
                        names.join(", ")
                    )
                };
                (dir.display().to_string(), "delete".to_string(), detail)
            }
            Err(err) => (
                "(unavailable)".to_string(),
                "delete".to_string(),
                format!("Delete leftover *.tmp files ({err})."),
            ),
        },
        CLEAR_CORRUPT_UPDATE_CACHE => match ctx.update_cache_file() {
            Some(path) => (
                path.display().to_string(),
                "delete".to_string(),
                format!("Delete corrupt update cache file {}.", path.display()),
            ),
            None => (
                "(unavailable)".to_string(),
                "delete".to_string(),
                "Delete corrupt update cache file (config dir unavailable).".to_string(),
            ),
        },
        _ => (
            "(none)".to_string(),
            "none".to_string(),
            format!("No safe repair registered for `{repair_id}`."),
        ),
    };
    PlannedRepair {
        repair_id: repair_id.to_string(),
        check_id: check_id.to_string(),
        target,
        action,
        summary,
    }
}

fn list_temp_files(dir: &Path) -> Vec<String> {
    let Ok(meta) = fs::symlink_metadata(dir) else {
        return Vec::new();
    };
    if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
        return Vec::new();
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut names = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if !name.ends_with(".tmp") {
            continue;
        }
        let Ok(file_meta) = fs::symlink_metadata(entry.path()) else {
            continue;
        };
        if !file_meta.file_type().is_symlink() && file_meta.file_type().is_file() {
            names.push(name);
        }
    }
    names.sort();
    names
}

pub fn apply(ctx: &DoctorContext, repair_id: &str, check_id: &str) -> RepairResult {
    let outcome = match repair_id {
        FIX_TOKEN_PERMISSIONS => match ctx.tokens_file() {
            Some(path) => restrict_file(&path, PRIVATE_FILE_MODE, "token file"),
            None => Err("Configuration directory is unavailable.".to_string()),
        },
        FIX_LOCK_PERMISSIONS => match ctx.tokens_file() {
            Some(path) => restrict_file(
                &crate::auth::token::lock_path_for(&path),
                PRIVATE_FILE_MODE,
                "session lock file",
            ),
            None => Err("Configuration directory is unavailable.".to_string()),
        },
        FIX_CONFIG_DIR_PERMISSIONS => match &ctx.config_dir {
            Ok(dir) => restrict_dir(dir, PRIVATE_DIR_MODE),
            Err(err) => Err(err.clone()),
        },
        FIX_PROJECT_CONFIG_PERMISSIONS => {
            restrict_file(&ctx.cwd.join(CONFIG_FILE), PRIVATE_FILE_MODE, CONFIG_FILE)
        }
        CLEAN_STALE_TEMP_FILES => match &ctx.config_dir {
            Ok(dir) => clean_temp_files(dir),
            Err(err) => Err(err.clone()),
        },
        CLEAR_CORRUPT_UPDATE_CACHE => match ctx.update_cache_file() {
            Some(path) => clear_corrupt_cache(&path),
            None => Err("Configuration directory is unavailable.".to_string()),
        },
        _ => Err(format!("No safe repair registered for `{repair_id}`.")),
    };

    match outcome {
        Ok(message) => RepairResult {
            repair_id: repair_id.to_string(),
            check_id: check_id.to_string(),
            applied: true,
            message,
        },
        Err(message) => RepairResult {
            repair_id: repair_id.to_string(),
            check_id: check_id.to_string(),
            applied: false,
            message,
        },
    }
}

fn restrict_file(path: &Path, mode: u32, label: &str) -> Result<String, String> {
    let meta =
        fs::symlink_metadata(path).map_err(|err| format!("Could not inspect {label}: {err}"))?;
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        return Err(format!(
            "Refusing to change permissions on non-regular {label}."
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(mode))
            .map_err(|err| format!("Could not restrict {label} permissions: {err}"))?;
        Ok(format!("Restricted {label} permissions to {mode:04o}."))
    }
    #[cfg(not(unix))]
    {
        let _ = mode;
        Err(format!(
            "POSIX file mode repair for {label} is not applicable on this platform."
        ))
    }
}

fn restrict_dir(dir: &Path, mode: u32) -> Result<String, String> {
    let meta = fs::symlink_metadata(dir)
        .map_err(|err| format!("Could not inspect configuration directory: {err}"))?;
    if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
        return Err(
            "Refusing to change permissions on a non-directory configuration path.".to_string(),
        );
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(dir, fs::Permissions::from_mode(mode)).map_err(|err| {
            format!("Could not restrict configuration directory permissions: {err}")
        })?;
        Ok(format!(
            "Restricted configuration directory permissions to {mode:04o}."
        ))
    }
    #[cfg(not(unix))]
    {
        let _ = mode;
        Err("POSIX directory mode repair is not applicable on this platform.".to_string())
    }
}

/// Remove regular, non-symlink `*.tmp` files in `dir`. Returns removed count.
pub fn remove_temp_files(dir: &Path) -> Result<Vec<String>, String> {
    let meta = match fs::symlink_metadata(dir) {
        Ok(meta) => meta,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(err) => return Err(format!("Could not inspect configuration directory: {err}")),
    };
    if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
        return Err("Refusing to scan a symlinked configuration directory.".to_string());
    }
    let entries = fs::read_dir(dir)
        .map_err(|err| format!("Could not list configuration directory: {err}"))?;
    let mut removed = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if !name.ends_with(".tmp") {
            continue;
        }
        let path = entry.path();
        let Ok(file_meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if file_meta.file_type().is_symlink() || !file_meta.file_type().is_file() {
            continue;
        }
        if fs::remove_file(&path).is_ok() {
            removed.push(name);
        }
    }
    removed.sort();
    Ok(removed)
}

fn clean_temp_files(dir: &Path) -> Result<String, String> {
    let removed = remove_temp_files(dir)?;
    if removed.is_empty() {
        Ok("No leftover temporary files needed removal.".to_string())
    } else {
        Ok(format!(
            "Removed {} leftover temporary file(s) from the configuration directory.",
            removed.len()
        ))
    }
}

fn clear_corrupt_cache(path: &Path) -> Result<String, String> {
    let meta = fs::symlink_metadata(path)
        .map_err(|err| format!("Could not inspect update cache: {err}"))?;
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        return Err("Refusing to remove a non-regular update cache path.".to_string());
    }
    // Only delete if it is genuinely unreadable or invalid JSON.
    let is_valid = fs::read_to_string(path)
        .ok()
        .and_then(|raw| serde_json::from_str::<crate::update::Cache>(&raw).ok())
        .is_some();
    if is_valid {
        return Err("Update cache is valid; leaving it untouched.".to_string());
    }
    fs::remove_file(path).map_err(|err| format!("Could not remove update cache: {err}"))?;
    Ok("Removed corrupt update cache (it will regenerate automatically).".to_string())
}
