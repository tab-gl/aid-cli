//! JavaScript SDK installation through a fake package manager on `PATH`.
#![cfg(unix)]

mod support;

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use aid_cli::project::detect::Project;
use aid_cli::project::SdkMode;
use aid_cli::sdk::install::{install_js_sdk, STATUS_INSTALLED, STATUS_INSTALL_FAILED};

fn fake_npm(script: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "aidc-npm-{}-{}",
        std::process::id(),
        fastrand_suffix()
    ));
    fs::create_dir_all(&dir).unwrap();
    let npm = dir.join("npm");
    fs::write(&npm, format!("#!/bin/sh\n{script}\n")).unwrap();
    fs::set_permissions(&npm, fs::Permissions::from_mode(0o755)).unwrap();
    dir
}

fn fastrand_suffix() -> u128 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0)
}

fn project() -> Project {
    Project {
        kind: "node".to_string(),
        label: "test".to_string(),
        sdk: "ace-id-sdk".to_string(),
        sdk_mode: SdkMode::Build,
        package_manager: Some("npm".to_string()),
        sdk_path: None,
        sdk_version: None,
    }
}

fn install_with(bin: &Path, root: &Path) -> (String, Duration) {
    let original = std::env::var("PATH").unwrap_or_default();
    std::env::set_var("PATH", format!("{}:{original}", bin.display()));
    let started = Instant::now();
    let status = install_js_sdk(root, &project());
    let elapsed = started.elapsed();
    std::env::set_var("PATH", original);
    let _ = fs::remove_dir_all(bin);
    (status, elapsed)
}

#[test]
fn package_manager_failures_and_hangs_never_block_setup() {
    let root = std::env::temp_dir().join(format!("aidc-sdk-root-{}", std::process::id()));
    fs::create_dir_all(&root).unwrap();
    std::env::set_var("AIDC_SDK_INSTALL_TIMEOUT_MS", "500");

    // 1. A hung package manager is stopped at the deadline and reported as failed.
    let (status, elapsed) = install_with(&fake_npm("sleep 60 & sleep 60"), &root);
    assert_eq!(status, STATUS_INSTALL_FAILED);
    assert!(elapsed < Duration::from_secs(15), "took {elapsed:?}");

    // 2. A non-zero exit is a failed install, not a success.
    let (status, _) = install_with(&fake_npm("echo boom >&2; exit 3"), &root);
    assert_eq!(status, STATUS_INSTALL_FAILED);

    // 3. A chatty successful install completes with bounded output. Give slow
    // CI runners (such as macOS Intel) ample headroom for the 5 MB pipe.
    std::env::set_var("AIDC_SDK_INSTALL_TIMEOUT_MS", "10000");
    let (status, elapsed) = install_with(
        &fake_npm("head -c 5000000 /dev/zero | LC_ALL=C tr '\\0' x"),
        &root,
    );
    assert_eq!(status, STATUS_INSTALLED);
    assert!(elapsed < Duration::from_secs(15), "took {elapsed:?}");

    std::env::remove_var("AIDC_SDK_INSTALL_TIMEOUT_MS");
    let _ = fs::remove_dir_all(&root);
}
