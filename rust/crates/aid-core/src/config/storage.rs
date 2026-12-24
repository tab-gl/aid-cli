//! Atomic, permission-hardened filesystem writes.
//!
//! Every JSON document the CLI owns (tokens, `.aid.json`, the setup recovery
//! journal) is written through here: temp file in the same directory, restrictive
//! mode, `fsync`, then `rename`, so a crash never leaves a half-written file.

#[cfg(unix)]
use std::fs::File;
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::path::Path;

use serde_json::Value;

use crate::error::{AidError, ErrorKind, Result};
use crate::util;

#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;

pub const PRIVATE_FILE_MODE: u32 = 0o600;
pub const PRIVATE_DIR_MODE: u32 = 0o700;
pub const PUBLIC_FILE_MODE: u32 = 0o644;
/// Maximum size of a JSON configuration or token file read by the CLI (1 MiB).
pub const MAX_CONFIG_FILE_BYTES: u64 = 1024 * 1024;

fn refuse_symlink(path: &Path, kind: &str) -> Result<()> {
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_symlink() => Err(AidError::with_kind(
            ErrorKind::InvalidFileType,
            format!(
                "Refusing to operate on symlinked {kind}: {}",
                path.display()
            ),
        )),
        Ok(_) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err.into()),
    }
}

/// Restrict a directory to the current user (no-op on Windows). Refuses symlinks.
pub fn harden_dir(path: &Path) -> Result<()> {
    refuse_symlink(path, "directory")?;
    #[cfg(unix)]
    {
        match fs::set_permissions(path, fs::Permissions::from_mode(PRIVATE_DIR_MODE)) {
            Ok(()) => {}
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
            Err(err) => {
                return Err(AidError::new(format!(
                    "Could not restrict permissions on {}: {err}",
                    path.display()
                )))
            }
        }
    }
    #[cfg(not(unix))]
    let _ = path;
    Ok(())
}

/// Restrict a file to the given mode (no-op on Windows). Refuses symlinks.
pub fn harden_file(path: &Path, mode: u32) -> Result<()> {
    refuse_symlink(path, "file")?;
    #[cfg(unix)]
    {
        fs::set_permissions(path, fs::Permissions::from_mode(mode)).map_err(|err| {
            AidError::new(format!(
                "Could not restrict permissions on {}: {err}",
                path.display()
            ))
        })?;
    }
    #[cfg(not(unix))]
    {
        let _ = (path, mode);
    }
    Ok(())
}

/// Create `path` (and parents) as a private directory. Refuses symlinks at `path`.
pub fn ensure_private_dir(path: &Path) -> Result<()> {
    refuse_symlink(path, "directory")?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;

        let mut builder = fs::DirBuilder::new();
        builder.recursive(true);
        builder.mode(PRIVATE_DIR_MODE);
        builder.create(path).map_err(|err| {
            AidError::new(format!(
                "Could not create the configuration directory {}: {err}",
                path.display()
            ))
        })?;
    }
    #[cfg(not(unix))]
    {
        fs::create_dir_all(path).map_err(|err| {
            AidError::new(format!(
                "Could not create the configuration directory {}: {err}",
                path.display()
            ))
        })?;
    }
    harden_dir(path)
}

fn temp_path_for(path: &Path) -> Result<std::path::PathBuf> {
    let parent = path
        .parent()
        .ok_or_else(|| AidError::new("Refusing to write a file without a parent directory."))?;
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or_else(|| AidError::new("Refusing to write a file with an invalid name."))?;
    let mut random = [0u8; 8];
    getrandom::getrandom(&mut random)
        .map_err(|err| AidError::new(format!("Secure random source unavailable: {err}")))?;
    Ok(parent.join(format!(
        "{name}.{}.{}.tmp",
        std::process::id(),
        util::hex(&random)
    )))
}

/// Write bytes atomically with the requested file mode.
pub fn write_atomic(path: &Path, bytes: &[u8], mode: u32) -> Result<()> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)?;
        }
    }
    let temp = temp_path_for(path)?;

    let result = (|| -> Result<()> {
        let context = |err: std::io::Error| {
            AidError::new(format!("Could not write {}: {err}", display_name(path)))
        };
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(not(unix))]
        let _ = mode;
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(mode);
        }
        let mut file = options.open(&temp).map_err(context)?;
        #[cfg(unix)]
        file.set_permissions(fs::Permissions::from_mode(mode))
            .map_err(|err| {
                AidError::new(format!(
                    "Could not restrict permissions on {}: {err}",
                    display_name(path)
                ))
            })?;
        file.write_all(bytes).map_err(context)?;
        file.sync_all().map_err(context)?;
        drop(file);
        replace_file(&temp, path)?;
        sync_parent(path);
        Ok(())
    })();

    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}

/// Replace `target` with `source` atomically.
///
/// POSIX `rename(2)` replaces an existing destination, but the Windows
/// `MoveFileEx` wrapper in `std` refuses to overwrite, so a second token write
/// would fail there. `MoveFileExW` with `MOVEFILE_REPLACE_EXISTING` gives the
/// same semantics as POSIX. If it fails, the error is returned and the existing
/// destination is left untouched: the previous session is never deleted to make
/// room for the new one.
pub fn replace_file(source: &Path, target: &Path) -> Result<()> {
    #[cfg(windows)]
    {
        use std::os::windows::ffi::OsStrExt;

        #[link(name = "kernel32")]
        extern "system" {
            fn MoveFileExW(existing: *const u16, new: *const u16, flags: u32) -> i32;
        }
        const MOVEFILE_REPLACE_EXISTING: u32 = 0x1;
        const MOVEFILE_WRITE_THROUGH: u32 = 0x8;

        let to_wide = |path: &Path| -> Vec<u16> {
            path.as_os_str()
                .encode_wide()
                .chain(std::iter::once(0))
                .collect()
        };
        let existing = to_wide(source);
        let new = to_wide(target);
        // Transient sharing/access errors occur briefly on Windows when a
        // concurrent reader (or AV scanner) holds a read handle on `target`.
        // Retry briefly before returning the OS error; the existing file is
        // never removed to make room for the replacement.
        let mut last_err = None;
        for attempt in 0..8 {
            let ok = unsafe {
                MoveFileExW(
                    existing.as_ptr(),
                    new.as_ptr(),
                    MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
                )
            };
            if ok != 0 {
                return Ok(());
            }
            let err = std::io::Error::last_os_error();
            let raw = err.raw_os_error();
            let transient = matches!(raw, Some(5 | 32));
            last_err = Some(err);
            if !transient || attempt == 7 {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(5 * (attempt + 1)));
        }
        return Err(last_err
            .unwrap_or_else(|| std::io::Error::other("MoveFileExW failed"))
            .into());
    }
    #[cfg(not(windows))]
    {
        fs::rename(source, target)?;
        Ok(())
    }
}

/// Best-effort directory fsync so the rename itself is durable.
fn sync_parent(path: &Path) {
    #[cfg(unix)]
    if let Some(parent) = path.parent() {
        if let Ok(handle) = File::open(parent) {
            let _ = handle.sync_all();
        }
    }
    #[cfg(not(unix))]
    let _ = path;
}

/// Serialise `value` as pretty JSON and write it atomically.
///
/// v1 wrote `.aid.json` and the recovery journal with a trailing newline and
/// `tokens.json` without one; both forms are preserved for compatibility.
pub fn write_json_atomic(
    path: &Path,
    value: &Value,
    trailing_newline: bool,
    mode: u32,
) -> Result<()> {
    let mut text = serde_json::to_string_pretty(value)?;
    if trailing_newline {
        text.push('\n');
    }
    write_atomic(path, text.as_bytes(), mode)
}

/// Read a UTF-8 file, returning `None` when it does not exist.
pub fn read_to_string(path: &Path) -> Result<Option<String>> {
    match fs::read_to_string(path) {
        Ok(text) => Ok(Some(text)),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(err) => Err(AidError::new(format!(
            "Could not read {}: {err}",
            display_name(path)
        ))),
    }
}

/// Read a UTF-8 file but refuse symlinks, non-regular files, and files larger
/// than [`MAX_CONFIG_FILE_BYTES`].
pub fn read_to_string_checked(path: &Path) -> Result<Option<String>> {
    read_to_string_bounded(path, MAX_CONFIG_FILE_BYTES)
}

/// Read a UTF-8 file without following symlinks, verifying the opened descriptor
/// is a regular file and rejecting content larger than `max_bytes`.
pub fn read_to_string_bounded(path: &Path, max_bytes: u64) -> Result<Option<String>> {
    let invalid_type = || AidError::with_kind(ErrorKind::InvalidFileType, "INVALID_FILE_TYPE");

    #[cfg(not(unix))]
    {
        match fs::symlink_metadata(path) {
            Ok(meta) if meta.file_type().is_symlink() || !meta.file_type().is_file() => {
                return Err(invalid_type());
            }
            Ok(_) => {}
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(err) => return Err(err.into()),
        }
    }

    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW);
    }

    let file = match options.open(path) {
        Ok(file) => file,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        #[cfg(unix)]
        Err(err) if err.raw_os_error() == Some(libc::ELOOP) => return Err(invalid_type()),
        Err(err) => return Err(err.into()),
    };

    let metadata = file.metadata()?;
    if !metadata.file_type().is_file() {
        return Err(invalid_type());
    }
    if metadata.len() > max_bytes {
        return Err(AidError::new(format!(
            "{} exceeds the {max_bytes}-byte size limit.",
            display_name(path)
        )));
    }

    let mut bytes = Vec::new();
    file.take(max_bytes.saturating_add(1))
        .read_to_end(&mut bytes)?;
    if bytes.len() as u64 > max_bytes {
        return Err(AidError::new(format!(
            "{} exceeds the {max_bytes}-byte size limit.",
            display_name(path)
        )));
    }
    String::from_utf8(bytes)
        .map(Some)
        .map_err(|_| AidError::new(format!("{} is not valid UTF-8.", display_name(path))))
}

/// True when `path` exists (symlinks are not followed specially).
pub fn exists(path: &Path) -> Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(_) => Ok(true),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(err) => Err(AidError::new(format!(
            "Could not inspect {}: {err}",
            display_name(path)
        ))),
    }
}

fn display_name(path: &Path) -> String {
    path.file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("file")
        .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn temp_dir(tag: &str) -> std::path::PathBuf {
        let mut random = [0u8; 6];
        getrandom::getrandom(&mut random).expect("random");
        let dir = std::env::temp_dir().join(format!(
            "ace-id-storage-{tag}-{}-{}",
            std::process::id(),
            util::hex(&random)
        ));
        fs::create_dir_all(&dir).expect("temp dir");
        dir
    }

    #[test]
    fn write_atomic_replaces_content_and_leaves_no_temp_files() {
        let dir = temp_dir("atomic");
        let file = dir.join("tokens.json");
        write_json_atomic(&file, &json!({"a": 1}), false, PRIVATE_FILE_MODE).unwrap();
        write_json_atomic(&file, &json!({"a": 2}), false, PRIVATE_FILE_MODE).unwrap();

        let text = fs::read_to_string(&file).unwrap();
        assert!(text.contains("\"a\": 2"));
        assert!(!text.ends_with('\n'));

        let leftovers: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .filter_map(std::result::Result::ok)
            .filter(|entry| entry.file_name().to_string_lossy().ends_with(".tmp"))
            .collect();
        assert!(leftovers.is_empty(), "temporary files must be cleaned up");
        fs::remove_dir_all(&dir).ok();
    }

    #[cfg(unix)]
    #[test]
    fn written_files_are_private() {
        let dir = temp_dir("mode");
        let file = dir.join("tokens.json");
        write_json_atomic(&file, &json!({"a": 1}), false, PRIVATE_FILE_MODE).unwrap();
        let mode = fs::metadata(&file).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn repeated_writes_replace_the_destination() {
        // POSIX rename replaces; the Windows path uses MoveFileExW with
        // MOVEFILE_REPLACE_EXISTING. Either way the second write must succeed.
        let dir = temp_dir("replace");
        let file = dir.join("tokens.json");
        for value in 1..=5 {
            write_json_atomic(&file, &json!({ "n": value }), false, PRIVATE_FILE_MODE).unwrap();
        }
        let text = fs::read_to_string(&file).unwrap();
        assert!(text.contains("\"n\": 5"));
        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn readers_never_observe_a_partial_document() {
        // A writer rewrites the file while a reader keeps reading it: every read
        // must be a complete JSON document (the file may briefly be absent).
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::Arc;

        let dir = temp_dir("atomicity");
        let file = dir.join("state.json");
        let payload = json!({ "value": "x".repeat(4096) });
        write_json_atomic(&file, &payload, false, PRIVATE_FILE_MODE).unwrap();

        struct StopGuard(Arc<AtomicBool>);
        impl Drop for StopGuard {
            fn drop(&mut self) {
                self.0.store(true, Ordering::Release);
            }
        }

        let stop = Arc::new(AtomicBool::new(false));
        let writer_guard = StopGuard(Arc::clone(&stop));
        let writer_path = file.clone();
        let writer = std::thread::spawn(move || {
            let _guard = writer_guard;
            let started = std::time::Instant::now();
            let mut written = 0usize;
            while written < 100 && started.elapsed() < std::time::Duration::from_secs(10) {
                match write_json_atomic(&writer_path, &payload, false, PRIVATE_FILE_MODE) {
                    Ok(()) => written += 1,
                    // Under tight uncoordinated polling on Windows, a reader's
                    // open handle can briefly reject MoveFileExW even with retries.
                    #[cfg(windows)]
                    Err(_) => std::thread::yield_now(),
                    #[cfg(not(windows))]
                    Err(err) => panic!("write_json_atomic failed: {err}"),
                }
            }
            assert!(written > 0, "writer completed zero writes");
        });

        let mut reads = 0;
        while !stop.load(Ordering::Acquire) {
            match fs::read_to_string(&file) {
                Ok(text) => {
                    let parsed: serde_json::Value = serde_json::from_str(&text)
                        .expect("a reader must never see a partial document");
                    assert_eq!(parsed["value"].as_str().unwrap().len(), 4096);
                    reads += 1;
                    #[cfg(windows)]
                    std::thread::yield_now();
                }
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
                #[cfg(windows)]
                Err(err) if err.kind() == std::io::ErrorKind::PermissionDenied => {
                    std::thread::yield_now();
                }
                Err(err) => panic!("unexpected read error: {err}"),
            }
        }
        writer.join().unwrap();
        assert!(reads > 0, "the reader should have observed the file");
        fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn oversize_files_are_rejected() {
        let dir = temp_dir("oversize");
        let file = dir.join("big.json");
        fs::write(&file, vec![b'a'; 128]).unwrap();
        assert!(read_to_string_bounded(&file, 64).is_err());
        assert_eq!(
            read_to_string_bounded(&file, 128).unwrap().unwrap().len(),
            128
        );
        fs::remove_dir_all(&dir).ok();
    }

    #[cfg(unix)]
    #[test]
    fn symlinked_secret_files_are_rejected() {
        let dir = temp_dir("symlink");
        let target = dir.join("real.json");
        fs::write(&target, "{}").unwrap();
        let link = dir.join("link.json");
        std::os::unix::fs::symlink(&target, &link).unwrap();
        assert!(read_to_string_checked(&link).is_err());

        let target_dir = dir.join("real_dir");
        fs::create_dir_all(&target_dir).unwrap();
        let dir_link = dir.join("link_dir");
        std::os::unix::fs::symlink(&target_dir, &dir_link).unwrap();
        assert!(ensure_private_dir(&dir_link).is_err());
        fs::remove_dir_all(&dir).ok();
    }

    #[cfg(windows)]
    #[test]
    fn windows_failed_replace_preserves_the_existing_file() {
        use std::os::windows::fs::OpenOptionsExt;

        let dir = temp_dir("windows-replace");
        let file = dir.join("tokens.json");
        write_atomic(&file, b"previous session", PRIVATE_FILE_MODE).unwrap();

        // Share mode 0: while held, nothing may replace or delete the file.
        let held = OpenOptions::new()
            .read(true)
            .share_mode(0)
            .open(&file)
            .unwrap();
        let result = write_atomic(&file, b"new session", PRIVATE_FILE_MODE);
        drop(held);

        assert!(
            result.is_err(),
            "replacement must fail while the file is held"
        );
        assert_eq!(fs::read(&file).unwrap(), b"previous session");
        let leftovers = fs::read_dir(&dir)
            .unwrap()
            .filter_map(std::result::Result::ok)
            .filter(|entry| entry.file_name().to_string_lossy().ends_with(".tmp"))
            .count();
        assert_eq!(leftovers, 0);
        fs::remove_dir_all(&dir).ok();
    }
}
