//! `aid sdk` — inspect, install, upgrade, and repair project SDK dependencies.

use std::path::Path;

use serde_json::{json, Value};

use crate::config::{project_config, Config};
use crate::error::{AidError, Result};
use crate::project::{detect::detect_project_in, installed_sdk_version, SdkMode};
use crate::sdk::install::{
    self, install_android_sdk, package_install_command, package_install_version_command,
    package_restore_command, package_upgrade_command, run_package_command, ANDROID_SDK_ASSET,
    ANDROID_SDK_DIR, ANDROID_SDK_RELEASE,
};
use crate::sdk::{self, SdkStatus};
use crate::terminal::{bold, dim, info, json_output, success, warn};

const USAGE: &str = "Usage: aid sdk <status|install|pin|unpin|upgrade|repair> [options]";

pub fn run(argv: &[String]) -> Result<()> {
    let Some(first) = argv.first().map(String::as_str) else {
        print_help();
        return Err(AidError::new(USAGE));
    };

    if matches!(first, "--help" | "-h" | "help") {
        print_help();
        return Ok(());
    }

    let rest = &argv[1..];
    match first {
        "status" => run_status(rest),
        "install" => run_install(rest),
        "pin" => run_pin(rest),
        "unpin" => run_unpin(rest),
        "upgrade" | "update" => run_upgrade(rest),
        "repair" => run_repair(rest),
        other => Err(AidError::new(format!(
            "Unknown sdk subcommand: {other}\n{USAGE}"
        ))),
    }
}

fn print_help() {
    println!(
        "\
{USAGE}

SUBCOMMANDS
  status [--json]                  Inspect detected SDK, version compatibility, pin, and checksums
  install [<version>] [--force]    Install the project SDK (optionally at an exact version)
  pin <version> [--json]           Pin the project SDK version in .aid.json
  unpin [--json]                   Remove the pinned SDK version from .aid.json
  upgrade [--force]                Upgrade the project SDK (respects sdk_pin unless --force)
  repair                           Restore a missing, mismatched, or corrupted SDK installation"
    );
}

fn current_root() -> Result<std::path::PathBuf> {
    std::env::current_dir()
        .map_err(|err| AidError::new(format!("Could not inspect project directory: {err}")))
}

fn run_status(argv: &[String]) -> Result<()> {
    let mut as_json = false;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("Usage: aid sdk status [--json]");
                return Ok(());
            }
            "--json" => as_json = true,
            other => {
                return Err(AidError::new(format!(
                    "Unknown flag for `aid sdk status`: {other}\nUsage: aid sdk status [--json]"
                )));
            }
        }
    }

    let root = current_root()?;
    let status = sdk::inspect_status(&root)?;
    if as_json {
        println!(
            "{}",
            serde_json::to_string_pretty(&status)
                .map_err(|err| AidError::new(format!("Could not serialize SDK status: {err}")))?
        );
        return Ok(());
    }

    print_status(&status);
    Ok(())
}

fn print_status(status: &SdkStatus) {
    println!("{}", bold("Ace ID SDK Status"));
    println!("  {:<18} {}", dim("Project:"), status.project_type);
    println!("  {:<18} {} ({})", dim("SDK:"), status.sdk, status.sdk_mode);
    if let Some(manager) = &status.package_manager {
        println!("  {:<18} {manager}", dim("Package manager:"));
    }
    if let Some(declared) = &status.declared_version {
        println!("  {:<18} {declared}", dim("Declared:"));
    }
    if let Some(installed) = &status.installed_version {
        println!("  {:<18} {installed}", dim("Installed:"));
    }
    if let Some(pinned) = &status.pinned_version {
        println!("  {:<18} {pinned}", dim("Pinned:"));
    }
    if status.legacy_sdk_detected {
        println!(
            "  {:<18} {} (renamed to {})",
            dim("Legacy SDK:"),
            crate::project::LEGACY_SDK_PACKAGE,
            crate::project::SDK_PACKAGE
        );
    }
    if let Some(compatible) = status.compatible {
        let label = if compatible { "yes" } else { "no" };
        println!("  {:<18} {label}", dim("Compatible:"));
    }
    if let Some(path) = &status.artifact_path {
        println!("  {:<18} {path}", dim("Artifact:"));
    }
    if let Some(verified) = status.artifact_verified {
        let label = if verified { "verified" } else { "failed" };
        println!("  {:<18} {label}", dim("Checksum:"));
    }
    if status.issues.is_empty() {
        success("No SDK issues detected.");
    } else {
        println!();
        for issue in &status.issues {
            warn(issue);
        }
    }
}

fn parse_force(argv: &[String], usage: &str) -> Result<Option<bool>> {
    let mut force = false;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("{usage}");
                return Ok(None);
            }
            "--force" | "-f" => force = true,
            other => {
                return Err(AidError::new(format!("Unknown flag: {other}\n{usage}")));
            }
        }
    }
    Ok(Some(force))
}

fn run_install(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid sdk install [<version>] [--force]";
    let mut force = false;
    let mut requested_version: Option<String> = None;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("{usage}");
                return Ok(());
            }
            "--force" | "-f" => force = true,
            other if other.starts_with('-') => {
                return Err(AidError::new(format!("Unknown flag: {other}\n{usage}")));
            }
            other if requested_version.is_none() => {
                requested_version = Some(sdk::validate_version(other)?);
            }
            other => {
                return Err(AidError::new(format!(
                    "Unexpected argument: {other}\n{usage}"
                )));
            }
        }
    }
    let root = current_root()?;
    let project = detect_project_in(&root)?;
    let status_before = sdk::inspect_status(&root)?;
    let desired_version = requested_version.or(status_before.pinned_version.clone());

    match project.sdk_mode {
        SdkMode::Manual => {
            info(&format!(
                "{} projects use manual SDK setup; no package was installed.",
                project.label
            ));
            Ok(())
        }
        SdkMode::Build => {
            let manager = project.package_manager.as_deref().unwrap_or("npm");
            let declared = install::has_dependency(&root, &project.sdk);
            let installed = installed_sdk_version(&root, &project.sdk);
            let matches_desired = match (&desired_version, &installed) {
                (Some(want), Some(have)) => want == have,
                (None, Some(_)) => true,
                _ => false,
            };
            if declared && matches_desired && !force {
                success(&format!(
                    "{} is already installed ({}).",
                    project.sdk,
                    installed.as_deref().unwrap_or("unknown")
                ));
                return Ok(());
            }
            let (exe, args) = match &desired_version {
                Some(ver) => package_install_version_command(manager, &project.sdk, ver),
                None => package_install_command(manager, &project.sdk),
            };
            info(&format!("Running `{} {}`...", exe, args.join(" ")));
            run_package_command(&root, &exe, &args)?;
            let version = installed_sdk_version(&root, &project.sdk).or(desired_version);
            sync_project_sdk_metadata(&root, None, version.as_deref())?;
            success(&format!(
                "Installed {}{}.",
                project.sdk,
                version
                    .as_deref()
                    .map(|v| format!("@{v}"))
                    .unwrap_or_default()
            ));
            Ok(())
        }
        SdkMode::Android => {
            if let Some(ver) = &desired_version {
                if ver != ANDROID_SDK_RELEASE {
                    return Err(AidError::with_kind(
                        crate::error::ErrorKind::SdkError,
                        format!(
                            "Android SDK version `{ver}` is not supported; only `{ANDROID_SDK_RELEASE}` has a verified SHA-256 checksum."
                        ),
                    ));
                }
            }
            let config = Config::from_env()?;
            let status = sdk::inspect_status(&root)?;
            if status.artifact_verified == Some(true) && !force {
                let default_path = format!("{ANDROID_SDK_DIR}/{ANDROID_SDK_ASSET}");
                success(&format!(
                    "Android SDK {} is already installed and verified at {}.",
                    ANDROID_SDK_RELEASE,
                    status.artifact_path.as_deref().unwrap_or(&default_path)
                ));
                return Ok(());
            }
            let relative = install_android_sdk(&config, &root)?;
            sync_project_sdk_metadata(&root, Some(&relative), Some(ANDROID_SDK_RELEASE))?;
            success(&format!(
                "Installed and verified Android SDK {ANDROID_SDK_RELEASE} at {relative}."
            ));
            Ok(())
        }
    }
}

fn run_pin(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid sdk pin <version> [--json]";
    let mut raw_version: Option<String> = None;
    let mut as_json = false;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("{usage}");
                return Ok(());
            }
            "--json" => as_json = true,
            other if other.starts_with('-') => {
                return Err(AidError::new(format!("Unknown flag: {other}\n{usage}")));
            }
            other if raw_version.is_none() => raw_version = Some(other.to_string()),
            other => {
                return Err(AidError::new(format!(
                    "Unexpected argument: {other}\n{usage}"
                )));
            }
        }
    }
    let Some(raw) = raw_version else {
        return Err(AidError::new(usage));
    };
    let version = sdk::validate_version(&raw)?;
    let root = current_root()?;
    let project = detect_project_in(&root)?;
    if project.sdk_mode == SdkMode::Android && version != ANDROID_SDK_RELEASE {
        return Err(AidError::with_kind(
            crate::error::ErrorKind::SdkError,
            format!(
                "Android SDK can only be pinned to verified release `{ANDROID_SDK_RELEASE}`."
            ),
        ));
    }

    let file = root.join(project_config::CONFIG_FILE);
    let mut doc = project_config::read(&file, project_config::CONFIG_FILE)?
        .unwrap_or_default();
    if !doc.contains_key("sdk") && !project.sdk.is_empty() {
        doc.insert("sdk".to_string(), json!(project.sdk));
    }
    doc.insert("sdk_pin".to_string(), json!(version));
    project_config::write(&file, &doc)?;

    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "sdk": project.sdk,
            "pinned_version": version,
            "config_file": project_config::CONFIG_FILE,
        }));
    } else {
        success(&format!(
            "Pinned {} to {version} in {}.",
            if project.sdk.is_empty() {
                "SDK"
            } else {
                &project.sdk
            },
            project_config::CONFIG_FILE
        ));
    }
    Ok(())
}

fn run_unpin(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid sdk unpin [--json]";
    let mut as_json = false;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("{usage}");
                return Ok(());
            }
            "--json" => as_json = true,
            other => {
                return Err(AidError::new(format!("Unknown flag: {other}\n{usage}")));
            }
        }
    }
    let root = current_root()?;
    let file = root.join(project_config::CONFIG_FILE);
    let mut previous = None;
    if let Some(mut doc) = project_config::read(&file, project_config::CONFIG_FILE)? {
        previous = doc
            .remove("sdk_pin")
            .and_then(|v| v.as_str().map(str::to_string));
        if previous.is_some() {
            project_config::write(&file, &doc)?;
        }
    }
    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "pinned_version": null,
            "previous_pin": previous,
        }));
    } else if let Some(prev) = previous {
        success(&format!(
            "Removed SDK version pin ({prev}) from {}.",
            project_config::CONFIG_FILE
        ));
    } else {
        info("No SDK version pin is currently configured.");
    }
    Ok(())
}

fn run_upgrade(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid sdk upgrade [--force]";
    let Some(force) = parse_force(argv, usage)? else {
        return Ok(());
    };
    let root = current_root()?;
    let project = detect_project_in(&root)?;
    let status_before = sdk::inspect_status(&root)?;
    if let Some(pin) = &status_before.pinned_version {
        if !force {
            return Err(AidError::with_kind(
                crate::error::ErrorKind::SdkError,
                format!(
                    "SDK is pinned to {pin} in {}. Run `aid sdk unpin` or pass --force to upgrade.",
                    project_config::CONFIG_FILE
                ),
            ));
        }
    }

    match project.sdk_mode {
        SdkMode::Manual => {
            info(&format!(
                "{} projects use manual SDK setup; update your script include directly.",
                project.label
            ));
            Ok(())
        }
        SdkMode::Build => {
            let manager = project.package_manager.as_deref().unwrap_or("npm");
            if !install::has_dependency(&root, &project.sdk) && !force {
                return Err(AidError::new(format!(
                    "{} is not listed in package.json. Run `aid sdk install` first, or pass --force.",
                    project.sdk
                )));
            }
            let (exe, args) = package_upgrade_command(manager, &project.sdk);
            info(&format!("Running `{} {}`...", exe, args.join(" ")));
            run_package_command(&root, &exe, &args)?;
            let version = installed_sdk_version(&root, &project.sdk);
            sync_project_sdk_metadata(&root, None, version.as_deref())?;
            success(&format!(
                "Upgraded {}{}.",
                project.sdk,
                version
                    .as_deref()
                    .map(|v| format!(" to {v}"))
                    .unwrap_or_default()
            ));
            Ok(())
        }
        SdkMode::Android => {
            let status = sdk::inspect_status(&root)?;
            if status.artifact_verified == Some(true) && !force {
                success(&format!(
                    "Android SDK is already at the pinned release ({ANDROID_SDK_RELEASE})."
                ));
                return Ok(());
            }
            let config = Config::from_env()?;
            let relative = install_android_sdk(&config, &root)?;
            sync_project_sdk_metadata(&root, Some(&relative), Some(ANDROID_SDK_RELEASE))?;
            success(&format!(
                "Installed pinned Android SDK {ANDROID_SDK_RELEASE} at {relative}."
            ));
            Ok(())
        }
    }
}

fn run_repair(argv: &[String]) -> Result<()> {
    if let Some(arg) = argv.first() {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("Usage: aid sdk repair");
                return Ok(());
            }
            other => {
                return Err(AidError::new(format!(
                    "Unknown flag for `aid sdk repair`: {other}\nUsage: aid sdk repair"
                )));
            }
        }
    }

    let root = current_root()?;
    let status = sdk::inspect_status(&root)?;
    if status.issues.is_empty() {
        success("SDK installation is already healthy; nothing to repair.");
        return Ok(());
    }

    let project = detect_project_in(&root)?;
    match project.sdk_mode {
        SdkMode::Manual => {
            info(&format!(
                "{} projects use manual SDK setup; nothing to repair automatically.",
                project.label
            ));
            Ok(())
        }
        SdkMode::Build => {
            let manager = project.package_manager.as_deref().unwrap_or("npm");
            let needs_restore = status.declared_version.is_some()
                && (status.installed_version.is_none() || status.compatible == Some(false));
            let needs_add = status.declared_version.is_none();

            if needs_restore {
                let (exe, args) = package_restore_command(manager);
                info(&format!("Running `{} {}`...", exe, args.join(" ")));
                run_package_command(&root, &exe, &args)?;
            } else if needs_add {
                let (exe, args) = package_install_command(manager, &project.sdk);
                info(&format!("Running `{} {}`...", exe, args.join(" ")));
                run_package_command(&root, &exe, &args)?;
            }

            let version = installed_sdk_version(&root, &project.sdk);
            sync_project_sdk_metadata(&root, None, version.as_deref())?;
            let after = sdk::inspect_status(&root)?;
            if after.issues.is_empty() {
                success("SDK installation repaired.");
                Ok(())
            } else {
                for issue in &after.issues {
                    warn(issue);
                }
                Err(AidError::new(
                    "SDK repair completed, but one or more issues remain.",
                ))
            }
        }
        SdkMode::Android => {
            let config = Config::from_env()?;
            let relative = install_android_sdk(&config, &root)?;
            sync_project_sdk_metadata(&root, Some(&relative), Some(ANDROID_SDK_RELEASE))?;
            success(&format!(
                "Reinstalled and verified Android SDK {ANDROID_SDK_RELEASE} at {relative}."
            ));
            Ok(())
        }
    }
}

fn sync_project_sdk_metadata(
    root: &Path,
    sdk_path: Option<&str>,
    sdk_version: Option<&str>,
) -> Result<()> {
    let file = root.join(project_config::CONFIG_FILE);
    let Some(mut config) = project_config::read(&file, project_config::CONFIG_FILE)? else {
        return Ok(());
    };
    let mut changed = false;
    if let Some(path) = sdk_path {
        if config.get("sdk_path").and_then(Value::as_str) != Some(path) {
            config.insert("sdk_path".to_string(), json!(path));
            changed = true;
        }
    }
    if let Some(version) = sdk_version {
        if config.get("sdk_version").and_then(Value::as_str) != Some(version) {
            config.insert("sdk_version".to_string(), json!(version));
            changed = true;
        }
    }
    if changed {
        project_config::write(&file, &config)?;
    }
    Ok(())
}
