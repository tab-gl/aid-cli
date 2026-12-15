//! Project detection, `.aid.json`, recovery journal, and SDK checks.

use std::path::Path;

use serde_json::Value;

use crate::cli::commands::setup::sdk_range_compatibility;
use crate::config::paths;
use crate::config::project_config::{CONFIG_FILE, RECOVERY_FILE};
use crate::config::storage;
use crate::doctor::{Category, CheckResult, DoctorContext};
use crate::project::detect::{
    declared_dependency_version, detect_project_in, installed_sdk_version, Project, SdkMode,
};
use crate::sdk::{verify_android_artifact, ANDROID_SDK_ASSET, ANDROID_SDK_DIR};
use crate::util;

pub fn check_project(ctx: &DoctorContext) -> Vec<CheckResult> {
    let mut results = Vec::new();
    let detected = detect_project_in(&ctx.cwd);

    match &detected {
        Ok(project) => {
            let mut check = CheckResult::pass(
                "project.detection",
                Category::Project,
                "Project detection",
                format!("{} ({}).", project.label, project.kind),
            )
            .with_evidence("kind", project.kind.clone())
            .with_evidence("label", project.label.clone())
            .with_evidence("sdk", project.sdk.clone());
            if let Some(pm) = &project.package_manager {
                check = check.with_evidence("package_manager", pm.clone());
            }
            results.push(check);
        }
        Err(err) => {
            results.push(
                CheckResult::fail(
                    "project.detection",
                    Category::Project,
                    "Project detection",
                    err.message().to_string(),
                )
                .with_remediation("Fix package.json syntax or structure in the current directory."),
            );
        }
    }

    results.push(check_project_config(ctx, detected.as_ref().ok()));
    results.push(check_recovery_journal(&ctx.cwd.join(RECOVERY_FILE)));
    results
}

fn check_project_config(ctx: &DoctorContext, project: Option<&Project>) -> CheckResult {
    let path = ctx.cwd.join(CONFIG_FILE);
    let raw = match storage::read_to_string_checked(&path) {
        Ok(None) => {
            return CheckResult::pass(
                "project.config",
                Category::Project,
                "Project configuration",
                "Current directory is not linked (no .aid.json).",
            )
            .with_evidence("linked", false);
        }
        Ok(Some(raw)) => raw,
        Err(err) if err.message() == "INVALID_FILE_TYPE" => {
            return CheckResult::fail(
                "project.config",
                Category::Project,
                "Project configuration",
                format!("{CONFIG_FILE} is a symlink or non-regular file."),
            )
            .with_remediation("Replace .aid.json with a regular file.");
        }
        Err(err) => {
            return CheckResult::fail(
                "project.config",
                Category::Project,
                "Project configuration",
                format!("Could not read {CONFIG_FILE}: {}", err.message()),
            );
        }
    };

    let value: Value = match serde_json::from_str(&raw) {
        Ok(value) => value,
        Err(_) => {
            return CheckResult::fail(
                "project.config",
                Category::Project,
                "Project configuration",
                format!("{CONFIG_FILE} contains invalid JSON."),
            )
            .with_remediation(
                "Repair .aid.json manually or relink with `aid link <app_id> --force`.",
            );
        }
    };
    let Some(doc) = value.as_object() else {
        return CheckResult::fail(
            "project.config",
            Category::Project,
            "Project configuration",
            format!("{CONFIG_FILE} must contain a JSON object."),
        )
        .with_remediation("Repair .aid.json manually or relink with `aid link <app_id> --force`.");
    };

    let mut errors = Vec::new();
    let mut warnings = Vec::new();
    let app_id = doc
        .get("app_id")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty());
    if app_id.is_none() {
        errors.push("Missing or invalid app_id.".to_string());
    }
    if let Some(client_id) = doc.get("client_id") {
        if !client_id.is_null() && !client_id.as_str().is_some_and(|s| !s.trim().is_empty()) {
            errors.push("Invalid client_id field.".to_string());
        }
    }
    if let Ok(config) = &ctx.config {
        if let Some(issuer) = doc.get("issuer").and_then(Value::as_str) {
            if issuer != config.issuer {
                errors.push(format!(
                    "Issuer mismatch: .aid.json uses {issuer}, active issuer is {}.",
                    config.issuer
                ));
            }
        }
    }
    if let Some(project) = project {
        if let Some(kind) = doc.get("project_type").and_then(Value::as_str) {
            if kind != project.kind {
                warnings.push(format!(
                    "Recorded project_type `{kind}` differs from detected `{}`.",
                    project.kind
                ));
            }
        }
        if let Some(sdk) = doc.get("sdk").and_then(Value::as_str) {
            if sdk != project.sdk {
                warnings.push(format!(
                    "Recorded sdk `{sdk}` differs from detected `{}`.",
                    project.sdk
                ));
            }
        }
    }

    let mut check = if !errors.is_empty() {
        CheckResult::fail(
            "project.config",
            Category::Project,
            "Project configuration",
            errors.join(" "),
        )
        .with_remediation("Check AIDC_ISSUER or run `aid link <app_id> --force`.")
    } else if !warnings.is_empty() {
        CheckResult::warning(
            "project.config",
            Category::Project,
            "Project configuration",
            warnings.join(" "),
        )
        .with_remediation("Run `aid link <app_id> --force` or `aid setup` to inspect drift.")
    } else {
        CheckResult::pass(
            "project.config",
            Category::Project,
            "Project configuration",
            format!("Linked to app {}.", app_id.unwrap_or("(unknown)")),
        )
    };
    check = check.with_evidence("linked", true);
    if let Some(id) = app_id {
        check = check.with_evidence("app_id", id);
    }
    if let Some(cid) = doc.get("client_id").and_then(Value::as_str) {
        check = check.with_evidence("client_id", cid);
    }
    check
}

fn check_recovery_journal(path: &Path) -> CheckResult {
    match storage::read_to_string_checked(path) {
        Ok(None) => CheckResult::pass(
            "project.recovery",
            Category::Project,
            "Setup recovery journal",
            "No interrupted setup record.",
        ),
        Ok(Some(raw)) => match serde_json::from_str::<Value>(&raw) {
            Ok(value) => {
                let stage = value
                    .get("stage")
                    .and_then(Value::as_str)
                    .unwrap_or("unknown");
                CheckResult::warning(
                    "project.recovery",
                    Category::Project,
                    "Setup recovery journal",
                    format!("{RECOVERY_FILE} is present (stage: {stage})."),
                )
                .with_evidence("stage", stage)
                .with_remediation(
                    "Run `aid setup --recover` to inspect or clean up interrupted setup resources.",
                )
            }
            Err(_) => CheckResult::fail(
                "project.recovery",
                Category::Project,
                "Setup recovery journal",
                format!("{RECOVERY_FILE} exists and contains invalid JSON."),
            )
            .with_remediation("Inspect .aid-setup-recovery.json manually before removing it."),
        },
        Err(err) if err.message() == "INVALID_FILE_TYPE" => CheckResult::fail(
            "project.recovery",
            Category::Project,
            "Setup recovery journal",
            format!("{RECOVERY_FILE} is a symlink or non-regular file."),
        ),
        Err(err) => CheckResult::warning(
            "project.recovery",
            Category::Project,
            "Setup recovery journal",
            format!("Could not read {RECOVERY_FILE}: {}", err.message()),
        ),
    }
}

pub fn check_sdk(ctx: &DoctorContext) -> Vec<CheckResult> {
    let Ok(project) = detect_project_in(&ctx.cwd) else {
        return vec![CheckResult::skipped(
            "sdk.status",
            Category::Sdk,
            "SDK status",
            "Skipped because project detection failed.",
        )];
    };

    let doc = storage::read_to_string_checked(&ctx.cwd.join(CONFIG_FILE))
        .ok()
        .flatten()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok());

    match project.sdk_mode {
        SdkMode::Manual => vec![CheckResult::pass(
            "sdk.status",
            Category::Sdk,
            "SDK status",
            "Manual integration (no build-time SDK required).",
        )
        .with_evidence("sdk", project.sdk)
        .with_evidence("mode", "manual")],
        SdkMode::Build => vec![check_js_sdk(&ctx.cwd, &project, doc.as_ref())],
        SdkMode::Android => vec![check_android_sdk(&ctx.cwd, &project, doc.as_ref())],
    }
}

fn check_js_sdk(root: &Path, project: &Project, doc: Option<&Value>) -> CheckResult {
    let manager = project.package_manager.as_deref().unwrap_or("npm");
    let manager_bin = if cfg!(windows) && manager == "bun" {
        "bun.exe"
    } else {
        manager
    };
    let manager_ok = util::command_exists(manager_bin) || util::command_exists(manager);
    let declared = declared_dependency_version(root, &project.sdk);
    let installed = installed_sdk_version(root, &project.sdk);
    let recorded = doc
        .and_then(|d| d.get("sdk_version"))
        .and_then(Value::as_str)
        .map(str::to_string);

    let legacy_pkg = declared_dependency_version(root, crate::project::LEGACY_SDK_PACKAGE);
    let legacy_cfg = doc.and_then(|d| d.get("sdk")).and_then(Value::as_str)
        == Some(crate::project::LEGACY_SDK_PACKAGE);
    let pinned = doc
        .and_then(|d| d.get("sdk_pin"))
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .map(str::to_string);

    let mut warnings = Vec::new();
    let mut errors = Vec::new();
    if legacy_pkg.is_some() || legacy_cfg {
        warnings.push(
            "Legacy `ace-id-sdk` detected; it was renamed to `ace-id`. Run `aid migrate`."
                .to_string(),
        );
    }
    if let (Some(pin), Some(inst)) = (&pinned, &installed) {
        if pin != inst {
            errors.push(format!(
                "SDK is pinned to {pin} in .aid.json, but installed version is {inst}."
            ));
        }
    }
    if !manager_ok {
        warnings.push(format!(
            "Package manager `{manager}` was not found on PATH."
        ));
    }
    if declared.is_none() {
        warnings.push(format!("{} is not declared in package.json.", project.sdk));
    }
    if declared.is_some() && installed.is_none() {
        warnings.push(format!(
            "{} is declared in package.json but not installed in node_modules.",
            project.sdk
        ));
    }
    if let (Some(range), Some(version)) = (&declared, &installed) {
        if sdk_range_compatibility(range, version) == Some(false) {
            errors.push(format!(
                "Installed {} {version} does not satisfy declared range {range}.",
                project.sdk
            ));
        }
    }
    if let (Some(rec), Some(inst)) = (&recorded, &installed) {
        if rec != inst {
            warnings.push(format!(
                "Recorded sdk_version {rec} differs from installed {inst}."
            ));
        }
    }

    let mut check = if !errors.is_empty() {
        CheckResult::fail("sdk.status", Category::Sdk, "SDK status", errors.join(" "))
            .with_remediation("Run `aid sdk repair` or reinstall dependencies.")
    } else if !warnings.is_empty() {
        CheckResult::warning(
            "sdk.status",
            Category::Sdk,
            "SDK status",
            warnings.join(" "),
        )
        .with_remediation("Run `aid sdk install` or `aid sdk repair`.")
    } else {
        CheckResult::pass(
            "sdk.status",
            Category::Sdk,
            "SDK status",
            format!(
                "{} {} matches declared range {}.",
                project.sdk,
                installed.as_deref().unwrap_or("?"),
                declared.as_deref().unwrap_or("?")
            ),
        )
    };
    check = check
        .with_evidence("sdk", project.sdk.clone())
        .with_evidence("mode", "build")
        .with_evidence("package_manager", manager)
        .with_evidence("package_manager_available", manager_ok);
    if let Some(d) = declared {
        check = check.with_evidence("declared_version", d);
    }
    if let Some(i) = installed {
        check = check.with_evidence("installed_version", i);
    }
    check
}

fn check_android_sdk(root: &Path, project: &Project, doc: Option<&Value>) -> CheckResult {
    let default_rel = format!("{ANDROID_SDK_DIR}/{ANDROID_SDK_ASSET}");
    let rel = doc
        .and_then(|d| d.get("sdk_path"))
        .and_then(Value::as_str)
        .unwrap_or(&default_rel);
    let resolved = match paths::ensure_within(root, Path::new(rel)) {
        Ok(path) => path,
        Err(_) => {
            return CheckResult::fail(
                "sdk.status",
                Category::Sdk,
                "SDK status",
                format!("Configured sdk_path `{rel}` escapes the project directory."),
            )
            .with_evidence("sdk", project.sdk.clone())
            .with_evidence("mode", "android")
            .with_remediation(
                "Set sdk_path inside the project directory and run `aid sdk repair`.",
            );
        }
    };

    if !resolved.is_file() {
        return CheckResult::warning(
            "sdk.status",
            Category::Sdk,
            "SDK status",
            format!("Android SDK artifact missing at {rel}."),
        )
        .with_evidence("sdk", project.sdk.clone())
        .with_evidence("mode", "android")
        .with_evidence("artifact_path", rel)
        .with_remediation("Run `aid sdk install` to download and verify the pinned 1.1 artifact.");
    }

    match verify_android_artifact(&resolved) {
        Ok(true) => CheckResult::pass(
            "sdk.status",
            Category::Sdk,
            "SDK status",
            format!("Android SDK 1.1 verified at {rel}."),
        )
        .with_evidence("sdk", project.sdk.clone())
        .with_evidence("mode", "android")
        .with_evidence("artifact_path", rel)
        .with_evidence("artifact_verified", true),
        Ok(false) => CheckResult::fail(
            "sdk.status",
            Category::Sdk,
            "SDK status",
            format!("Android SDK artifact at {rel} does not match the pinned 1.1 SHA-256."),
        )
        .with_evidence("sdk", project.sdk.clone())
        .with_evidence("mode", "android")
        .with_evidence("artifact_path", rel)
        .with_evidence("artifact_verified", false)
        .with_remediation("Run `aid sdk repair` to reinstall the verified artifact."),
        Err(err) => CheckResult::fail(
            "sdk.status",
            Category::Sdk,
            "SDK status",
            format!(
                "Could not read Android SDK artifact at {rel}: {}",
                err.message()
            ),
        )
        .with_evidence("artifact_path", rel),
    }
}
