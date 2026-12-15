//! SDK installation, version compatibility, checksum verification, and inspection.

pub mod install;
pub mod semver;
pub mod verify;

pub use install::{
    has_dependency, install_android_sdk, install_for_project, install_js_sdk, ANDROID_SDK_ASSET,
    ANDROID_SDK_DIR, ANDROID_SDK_RELEASE, ANDROID_SDK_REPO, SDK_INSTALL_TIMEOUT_ENV,
    SDK_RELEASE_BASE_ENV, STATUS_ALREADY_INSTALLED, STATUS_INSTALLED, STATUS_INSTALL_FAILED,
    STATUS_NOT_APPLICABLE, STATUS_SKIPPED,
};
pub use semver::range_compatibility;
pub use verify::{sha256_bytes, sha256_file, verify_android_artifact, ANDROID_SDK_SHA256};

use std::path::Path;

use serde::Serialize;

use crate::config::{paths, project_config};
use crate::error::Result;
use crate::project::{self, SdkMode};

/// Structured SDK inspection report matching `aid sdk status --json`.
#[derive(Debug, Clone, Serialize)]
pub struct SdkStatus {
    pub schema_version: u32,
    pub project_type: String,
    pub sdk: String,
    pub sdk_mode: String,
    pub package_manager: Option<String>,
    pub declared_version: Option<String>,
    pub installed_version: Option<String>,
    pub compatible: Option<bool>,
    pub artifact_path: Option<String>,
    pub artifact_verified: Option<bool>,
    pub issues: Vec<String>,
}

/// Inspect SDK state for the project at `root` without modifying any files.
pub fn inspect_status(root: &Path) -> Result<SdkStatus> {
    let detected = project::detect::detect_project_in(root)?;
    let config = project_config::read(
        &root.join(project_config::CONFIG_FILE),
        project_config::CONFIG_FILE,
    )?;
    let mut issues = Vec::new();

    match detected.sdk_mode {
        SdkMode::Build => {
            let declared_version = project::declared_dependency_version(root, &detected.sdk);
            let installed_version = project::installed_sdk_version(root, &detected.sdk);
            let compatible = match (declared_version.as_deref(), installed_version.as_deref()) {
                (Some(range), Some(installed)) => semver::range_compatibility(range, installed),
                _ => None,
            };

            match (&declared_version, &installed_version) {
                (None, _) => {
                    issues.push(format!("{} is not listed in package.json.", detected.sdk))
                }
                (Some(_), None) => issues.push(format!(
                    "{} is listed in package.json, but not installed in node_modules.",
                    detected.sdk
                )),
                (Some(range), Some(installed)) => {
                    if compatible == Some(false) {
                        issues.push(format!(
                            "Installed {} ({installed}) does not match package.json ({range}).",
                            detected.sdk
                        ));
                    }
                    if let Some(configured) = config
                        .as_ref()
                        .and_then(|map| map.get("sdk_version"))
                        .and_then(|v| v.as_str())
                    {
                        if configured != installed {
                            issues.push(format!(
                                ".aid.json records sdk_version {configured}, but {installed} is installed."
                            ));
                        }
                    }
                }
            }

            Ok(SdkStatus {
                schema_version: 1,
                project_type: detected.kind,
                sdk: detected.sdk,
                sdk_mode: "build".to_string(),
                package_manager: detected.package_manager,
                declared_version,
                installed_version,
                compatible,
                artifact_path: None,
                artifact_verified: None,
                issues,
            })
        }
        SdkMode::Android => {
            let rel_path = config
                .as_ref()
                .and_then(|map| map.get("sdk_path"))
                .and_then(|v| v.as_str())
                .map(str::to_string)
                .unwrap_or_else(|| format!("libs/{}", install::ANDROID_SDK_ASSET));
            let (artifact_verified, installed_version) = match paths::ensure_within(
                root,
                Path::new(&rel_path),
            ) {
                Err(_) => {
                    issues.push(format!(
                        "Configured sdk_path `{rel_path}` escapes the project directory."
                    ));
                    (Some(false), None)
                }
                Ok(target) => match std::fs::symlink_metadata(&target) {
                    Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                        issues.push(format!("Android SDK artifact is missing at {rel_path}."));
                        (Some(false), None)
                    }
                    Err(err) => {
                        issues.push(format!("Could not inspect Android SDK artifact: {err}"));
                        (Some(false), None)
                    }
                    Ok(meta) if meta.file_type().is_symlink() || !meta.file_type().is_file() => {
                        issues.push(format!(
                            "Android SDK artifact at {rel_path} is a symlink or not a regular file."
                        ));
                        (Some(false), None)
                    }
                    Ok(_) => match verify::verify_android_artifact(&target) {
                        Ok(true) => (Some(true), Some(install::ANDROID_SDK_RELEASE.to_string())),
                        Ok(false) => {
                            issues.push(format!(
                                "Android SDK artifact at {rel_path} does not match the pinned {} checksum.",
                                install::ANDROID_SDK_RELEASE
                            ));
                            (Some(false), None)
                        }
                        Err(err) => {
                            issues.push(format!("Could not read Android SDK artifact: {err}"));
                            (Some(false), None)
                        }
                    },
                },
            };

            Ok(SdkStatus {
                schema_version: 1,
                project_type: detected.kind,
                sdk: detected.sdk,
                sdk_mode: "android".to_string(),
                package_manager: None,
                declared_version: Some(install::ANDROID_SDK_RELEASE.to_string()),
                installed_version,
                compatible: artifact_verified,
                artifact_path: Some(rel_path),
                artifact_verified,
                issues,
            })
        }
        SdkMode::Manual => Ok(SdkStatus {
            schema_version: 1,
            project_type: detected.kind,
            sdk: detected.sdk,
            sdk_mode: "manual".to_string(),
            package_manager: None,
            declared_version: None,
            installed_version: None,
            compatible: None,
            artifact_path: None,
            artifact_verified: None,
            issues,
        }),
    }
}
