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
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pinned_version: Option<String>,
    pub compatible: Option<bool>,
    pub legacy_sdk_detected: bool,
    pub artifact_path: Option<String>,
    pub artifact_verified: Option<bool>,
    pub issues: Vec<String>,
}

/// Validate a project SDK version string (`1.1`, `0.2.5`, `1.2.3-rc.1`, etc.).
pub fn validate_version(raw: &str) -> crate::error::Result<String> {
    let trimmed = raw.trim().strip_prefix('v').unwrap_or(raw.trim());
    if trimmed.is_empty() || trimmed.len() > 64 {
        return Err(crate::error::AidError::with_kind(
            crate::error::ErrorKind::SdkError,
            format!("Invalid SDK version `{raw}`."),
        ));
    }
    let valid_chars = trimmed
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '+'));
    let starts_digit = trimmed.chars().next().is_some_and(|c| c.is_ascii_digit());
    let has_dot = trimmed.contains('.');
    if !valid_chars || !starts_digit || !has_dot || trimmed.contains("..") {
        return Err(crate::error::AidError::with_kind(
            crate::error::ErrorKind::SdkError,
            format!("Invalid SDK version `{raw}`. Expected a version such as 0.2.5 or 1.1."),
        ));
    }
    Ok(trimmed.to_string())
}

/// Inspect SDK state for the project at `root` without modifying any files.
pub fn inspect_status(root: &Path) -> Result<SdkStatus> {
    let detected = project::detect::detect_project_in(root)?;
    let config = project_config::read(
        &root.join(project_config::CONFIG_FILE),
        project_config::CONFIG_FILE,
    )?;
    let pinned_version = config
        .as_ref()
        .and_then(|map| map.get("sdk_pin"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let legacy_in_config = config
        .as_ref()
        .and_then(|map| map.get("sdk"))
        .and_then(|v| v.as_str())
        == Some(project::LEGACY_SDK_PACKAGE);
    let mut issues = Vec::new();

    match detected.sdk_mode {
        SdkMode::Build => {
            let legacy_in_pkg =
                project::declared_dependency_version(root, project::LEGACY_SDK_PACKAGE).is_some();
            let legacy_sdk_detected = legacy_in_pkg || legacy_in_config;
            if legacy_sdk_detected {
                issues.push(format!(
                    "Legacy package `{}` was renamed to `{}`. Run `aid migrate` or reinstall `{}`.",
                    project::LEGACY_SDK_PACKAGE,
                    project::SDK_PACKAGE,
                    project::SDK_PACKAGE
                ));
            }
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
                    if let Some(pin) = &pinned_version {
                        if pin != installed {
                            issues.push(format!(
                                "SDK is pinned to {pin} in .aid.json, but {installed} is installed."
                            ));
                        }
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
                pinned_version,
                compatible,
                legacy_sdk_detected,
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

            if let Some(pin) = &pinned_version {
                if pin != install::ANDROID_SDK_RELEASE {
                    issues.push(format!(
                        "Android SDK is pinned to {pin}, but only {} has a verified SHA-256 checksum.",
                        install::ANDROID_SDK_RELEASE
                    ));
                }
            }
            Ok(SdkStatus {
                schema_version: 1,
                project_type: detected.kind,
                sdk: detected.sdk,
                sdk_mode: "android".to_string(),
                package_manager: None,
                declared_version: Some(install::ANDROID_SDK_RELEASE.to_string()),
                installed_version,
                pinned_version,
                compatible: artifact_verified,
                legacy_sdk_detected: false,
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
            pinned_version,
            compatible: None,
            legacy_sdk_detected: legacy_in_config,
            artifact_path: None,
            artifact_verified: None,
            issues,
        }),
    }
}
