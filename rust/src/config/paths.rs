//! Platform-specific directories.
//!
//! v1 used `os.homedir()` plus `XDG_CONFIG_HOME` on POSIX and `APPDATA` on
//! Windows. v2 reproduces those rules without pulling in a `dirs` dependency.

use std::path::{Path, PathBuf};

use crate::error::{AidError, Result};

/// Best-effort home directory lookup.
pub fn home_dir() -> Option<PathBuf> {
    home_dir_from(&|key| std::env::var_os(key).map(PathBuf::from))
}

fn home_dir_from(lookup: &impl Fn(&str) -> Option<PathBuf>) -> Option<PathBuf> {
    if cfg!(windows) {
        lookup("USERPROFILE")
            .filter(|path| !path.as_os_str().is_empty())
            .or_else(|| {
                let drive = lookup("HOMEDRIVE")?;
                let path = lookup("HOMEPATH")?;
                let mut home = drive;
                home.push(path);
                Some(home)
            })
    } else {
        lookup("HOME").filter(|path| !path.as_os_str().is_empty())
    }
}

/// The `aidc` configuration directory holding `tokens.json`.
pub fn config_dir() -> Result<PathBuf> {
    config_dir_from(|key| std::env::var_os(key).map(PathBuf::from))
}

pub fn config_dir_from(lookup: impl Fn(&str) -> Option<PathBuf>) -> Result<PathBuf> {
    if cfg!(windows) {
        let base = lookup("APPDATA")
            .filter(|path| !path.as_os_str().is_empty())
            .or_else(|| home_dir_from(&lookup))
            .ok_or_else(|| {
                AidError::new(
                    "Could not determine the configuration directory: no home directory found.",
                )
            })?;
        return Ok(base.join("aidc"));
    }

    let base = lookup("XDG_CONFIG_HOME")
        .filter(|path| !path.as_os_str().is_empty())
        .or_else(|| home_dir_from(&lookup).map(|home| home.join(".config")))
        .ok_or_else(|| {
            AidError::new(
                "Could not determine the configuration directory: no home directory found.",
            )
        })?;
    Ok(base.join("aidc"))
}

/// Path of the stored token file for the active profile.
pub fn tokens_file() -> Result<PathBuf> {
    let dir = config_dir()?;
    let active = crate::config::profiles::active_name_best_effort(&dir);
    Ok(crate::config::profiles::tokens_file_for(
        &dir,
        active.as_deref(),
    ))
}

/// Path of the update-check cache file.
pub fn update_cache_file() -> Result<PathBuf> {
    Ok(config_dir()?.join(crate::update::CACHE_FILE))
}

/// Resolve `path` against `root` and reject anything that escapes `root`,
/// including via live or dangling symlinks.
pub fn ensure_within(root: &Path, path: &Path) -> Result<PathBuf> {
    let resolved = if path.is_absolute() {
        path.to_path_buf()
    } else {
        root.join(path)
    };
    let normalized = normalize_lexically(&resolved);
    let root_normalized = normalize_lexically(root);
    if !normalized.starts_with(&root_normalized) {
        return Err(AidError::new(
            "Refusing to write outside the project directory.",
        ));
    }

    // If `root` does not exist yet (e.g. pure unit test paths), only the
    // lexical containment check can run.
    let Ok(canonical_root) = root.canonicalize() else {
        return Ok(normalized);
    };

    // Walk every relative component using `symlink_metadata` so a dangling
    // symlink (where `Path::exists()` is false) cannot bypass containment.
    let relative = normalized
        .strip_prefix(&root_normalized)
        .unwrap_or_else(|_| Path::new(""));
    let mut cursor = root_normalized.clone();
    for component in relative.components() {
        cursor.push(component.as_os_str());
        match std::fs::symlink_metadata(&cursor) {
            Ok(_meta) => match cursor.canonicalize() {
                Ok(target) => {
                    if !target.starts_with(&canonical_root) {
                        return Err(AidError::new(
                            "Refusing to write outside the project directory.",
                        ));
                    }
                }
                Err(_) => {
                    return Err(AidError::new(
                        "Refusing to write outside the project directory.",
                    ));
                }
            },
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => break,
            Err(_) => {
                return Err(AidError::new(
                    "Refusing to write outside the project directory.",
                ));
            }
        }
    }
    Ok(normalized)
}

/// Lexically normalise `.` and `..` without touching the filesystem.
pub fn normalize_lexically(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for component in path.components() {
        match component {
            std::path::Component::CurDir => {}
            std::path::Component::ParentDir => {
                if !out.pop() {
                    out.push("..");
                }
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn symlinked_directories_cannot_escape_the_project() {
        let base = std::env::temp_dir().join(format!("aidc-escape-{}", std::process::id()));
        let root = base.join("project");
        let outside = base.join("outside");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::create_dir_all(&outside).unwrap();
        std::os::unix::fs::symlink(&outside, root.join("libs")).unwrap();

        assert!(ensure_within(&root, Path::new("libs/library-release.aar")).is_err());
        // A normal, non-symlinked directory and a not-yet-created path still work.
        std::fs::create_dir_all(root.join("src")).unwrap();
        assert!(ensure_within(&root, Path::new("src/new/deep/file.txt")).is_ok());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn dangling_symlinks_cannot_pass_ensure_within() {
        let base = std::env::temp_dir().join(format!("aidc-dangling-{}", std::process::id()));
        let root = base.join("project");
        std::fs::create_dir_all(&root).unwrap();
        std::os::unix::fs::symlink(base.join("does-not-exist"), root.join("libs")).unwrap();
        assert!(ensure_within(&root, Path::new("libs/library-release.aar")).is_err());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn config_dir_from_uses_lookup_for_home() {
        assert!(config_dir_from(|_| None).is_err());
        let dir = config_dir_from(|key| match key {
            "HOME" | "USERPROFILE" => Some(PathBuf::from("/custom/home")),
            _ => None,
        })
        .unwrap();
        assert!(dir.starts_with("/custom/home"));
    }

    #[test]
    fn xdg_config_home_is_respected() {
        if cfg!(windows) {
            let dir = config_dir_from(|key| {
                (key == "APPDATA").then(|| PathBuf::from(r"C:\Users\dev\AppData\Roaming"))
            })
            .expect("dir");
            assert_eq!(dir, PathBuf::from(r"C:\Users\dev\AppData\Roaming\aidc"));
            return;
        }
        let dir =
            config_dir_from(|key| (key == "XDG_CONFIG_HOME").then(|| PathBuf::from("/tmp/xdg")))
                .expect("dir");
        assert_eq!(dir, PathBuf::from("/tmp/xdg/aidc"));
    }

    #[test]
    fn path_traversal_is_rejected() {
        let root = Path::new("/work/project");
        assert!(ensure_within(root, Path::new("../../etc/passwd")).is_err());
        assert!(ensure_within(root, Path::new("/etc/passwd")).is_err());
        assert_eq!(
            ensure_within(root, Path::new("libs/library-release.aar")).unwrap(),
            PathBuf::from("/work/project/libs/library-release.aar")
        );
    }

    #[test]
    fn lexical_normalisation_collapses_dot_segments() {
        assert_eq!(
            normalize_lexically(Path::new("/a/b/../c/./d")),
            PathBuf::from("/a/c/d")
        );
    }
}
