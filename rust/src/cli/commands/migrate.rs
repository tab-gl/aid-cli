//! `aid migrate` — inspect and migrate legacy `ace-id-cli` and `ace-id-sdk` state.
//!
//! v1 and v2 both store sessions in `<config_dir>/aidc/tokens.json`, so most
//! upgrades preserve authentication automatically. This command additionally:
//! * detects legacy `ace-id-cli` executables on `PATH` and prints the uninstall command;
//! * detects legacy config folders (`ace-id`, `ace-id-cli`, `~/.ace-id`) and
//!   safely copies `tokens.json` into `aidc/tokens.json` without overwriting an
//!   existing session (refusing symlinks);
//! * detects legacy `ace-id-sdk` references in `.aid.json` and `package.json`;
//! * detects leftover upgrade backup files (`.aid-backup-*.tmp` / `.aid-upgrade-*.tmp`).

use std::fs;
use std::path::{Path, PathBuf};

use serde::Serialize;
use serde_json::{json, Value};

use crate::config::project_config::CONFIG_FILE;
use crate::config::{paths, project_config, storage};
use crate::error::{AidError, ErrorKind, Result};
use crate::project::detect::detect_project_in;
use crate::project::{LEGACY_SDK_PACKAGE, SDK_PACKAGE};
use crate::terminal::{
    bold, confirm, dim, heading, info, is_interactive, json_output, success, warn,
};
use crate::util;

const USAGE: &str = "Usage: aid migrate [status|apply] [--dry-run] [--yes] [--json]";

#[derive(Debug, Clone, Serialize)]
pub struct MigrationItem {
    pub id: String,
    pub kind: &'static str,
    pub target: String,
    pub auto_applicable: bool,
    pub description: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct MigrationAction {
    pub id: String,
    pub applied: bool,
    pub message: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct MigrationPlan {
    pub config_dir: String,
    pub tokens_present: bool,
    pub legacy_binaries: Vec<String>,
    pub legacy_config_dirs: Vec<String>,
    pub legacy_sdk_files: Vec<String>,
    pub upgrade_artifacts: Vec<String>,
    pub items: Vec<MigrationItem>,
}

pub fn run(argv: &[String]) -> Result<()> {
    let mut apply = false;
    let mut dry_run = false;
    let mut assume_yes = false;
    let mut as_json = false;
    let mut sub_seen = false;

    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" | "help" => {
                println!(
                    "\
{USAGE}

SUBCOMMANDS
  status   Inspect legacy ace-id-cli / ace-id-sdk state without modifying files (default)
  apply    Apply safe automatic migrations (never overwrites existing tokens.json)

OPTIONS
  --dry-run    Preview automatic migration changes without writing files
  --yes, -y    Skip confirmation prompt when applying migrations
  --json       Emit machine-readable JSON output"
                );
                return Ok(());
            }
            "status" if !sub_seen => {
                sub_seen = true;
                apply = false;
            }
            "apply" if !sub_seen => {
                sub_seen = true;
                apply = true;
            }
            "--dry-run" => dry_run = true,
            "--yes" | "-y" => assume_yes = true,
            "--json" => as_json = true,
            other => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unknown argument for `aid migrate`: {other}\n{USAGE}"),
                ));
            }
        }
    }

    let config_dir = paths::config_dir()?;
    let cwd = std::env::current_dir()
        .map_err(|err| AidError::new(format!("Could not inspect project directory: {err}")))?;
    let exe_dir = std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(Path::to_path_buf));
    let plan = inspect(&config_dir, &cwd, exe_dir.as_deref())?;

    let mut actions = Vec::new();
    let auto_items: Vec<_> = plan.items.iter().filter(|i| i.auto_applicable).collect();

    if apply && !dry_run && !auto_items.is_empty() {
        let proceed = if assume_yes || as_json || !is_interactive() {
            true
        } else {
            heading("MIGRATION PREVIEW");
            for item in &auto_items {
                println!("  {}  {}", bold(&item.id), item.description);
            }
            println!();
            confirm(&format!(
                "  Apply {} safe migration(s)? [y/N] ",
                auto_items.len()
            ))?
        };
        if proceed {
            actions = apply_plan(&config_dir, &cwd, &plan);
        }
    }

    let tokens_after = config_dir.join("tokens.json").is_file();
    if as_json {
        let commands: Vec<String> = plan
            .items
            .iter()
            .filter_map(|i| i.command.clone())
            .collect();
        json_output(&json!({
            "schema_version": 1,
            "mode": if apply && !dry_run { "apply" } else { "status" },
            "dry_run": dry_run,
            "config_dir": plan.config_dir,
            "auth_preserved": tokens_after,
            "legacy_binaries": plan.legacy_binaries,
            "legacy_config_dirs": plan.legacy_config_dirs,
            "legacy_sdk_files": plan.legacy_sdk_files,
            "upgrade_artifacts": plan.upgrade_artifacts,
            "items": plan.items,
            "applied": actions,
            "commands": commands,
        }));
        return Ok(());
    }

    heading("MIGRATION STATUS");
    println!("  {:<20} {}", dim("Config directory:"), plan.config_dir);
    println!(
        "  {:<20} {}",
        dim("Session preserved:"),
        if tokens_after {
            "yes (tokens.json present)"
        } else {
            "no saved session found"
        }
    );

    if plan.items.is_empty() {
        success("No legacy `ace-id-cli` or `ace-id-sdk` migration items detected.");
        return Ok(());
    }

    println!();
    for item in &plan.items {
        let tag = if item.auto_applicable {
            "[auto]"
        } else {
            "[manual]"
        };
        println!("  {} {}  {}", dim(tag), bold(&item.id), item.description);
        if let Some(cmd) = &item.command {
            println!("      {} {cmd}", dim("Run:"));
        }
    }

    if !actions.is_empty() {
        println!();
        for action in &actions {
            if action.applied {
                success(&format!("{}: {}", action.id, action.message));
            } else {
                warn(&format!("{}: {}", action.id, action.message));
            }
        }
    } else if !auto_items.is_empty() && (!apply || dry_run) {
        println!();
        info(&format!(
            "Run `aid migrate apply` to apply {} safe automatic migration(s).",
            auto_items.len()
        ));
    }

    Ok(())
}

fn candidate_legacy_config_dirs(config_dir: &Path) -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Some(parent) = config_dir.parent() {
        for name in ["ace-id", "ace-id-cli"] {
            let candidate = parent.join(name);
            if candidate != config_dir {
                dirs.push(candidate);
            }
        }
    }
    if let Some(home) = paths::home_dir() {
        for name in [".ace-id", ".ace-id-cli"] {
            let candidate = home.join(name);
            if !dirs.contains(&candidate) && candidate != config_dir {
                dirs.push(candidate);
            }
        }
    }
    dirs
}

pub fn inspect(config_dir: &Path, cwd: &Path, exe_dir: Option<&Path>) -> Result<MigrationPlan> {
    let tokens_path = config_dir.join("tokens.json");
    let tokens_present = fs::symlink_metadata(&tokens_path)
        .map(|m| m.file_type().is_file())
        .unwrap_or(false);

    let legacy_binaries: Vec<String> = util::find_commands("ace-id-cli")
        .into_iter()
        .map(|p| p.display().to_string())
        .collect();

    let mut legacy_config_dirs = Vec::new();
    for candidate in candidate_legacy_config_dirs(config_dir) {
        if let Ok(meta) = fs::symlink_metadata(&candidate) {
            if !meta.file_type().is_symlink() && meta.file_type().is_dir() {
                legacy_config_dirs.push(candidate.display().to_string());
            }
        }
    }

    let mut legacy_sdk_files = Vec::new();
    let aid_json = cwd.join(CONFIG_FILE);
    let mut aid_json_has_legacy = false;
    if let Ok(Some(doc)) = project_config::read(&aid_json, CONFIG_FILE) {
        if doc.get("sdk").and_then(Value::as_str) == Some(LEGACY_SDK_PACKAGE) {
            aid_json_has_legacy = true;
            legacy_sdk_files.push(aid_json.display().to_string());
        }
    }

    let pkg_json = cwd.join("package.json");
    let mut pkg_json_has_legacy = false;
    if let Ok(Some(raw)) = storage::read_to_string_checked(&pkg_json) {
        if let Ok(parsed) = serde_json::from_str::<Value>(&raw) {
            if crate::project::detect::has_dependency_entry(&parsed, LEGACY_SDK_PACKAGE) {
                pkg_json_has_legacy = true;
                legacy_sdk_files.push(pkg_json.display().to_string());
            }
        }
    }

    let mut upgrade_artifacts = Vec::new();
    if let Some(dir) = exe_dir {
        if let Ok(entries) = fs::read_dir(dir) {
            for entry in entries.flatten() {
                let name = entry.file_name().to_string_lossy().to_string();
                if (name.starts_with(".aid-backup-") || name.starts_with(".aid-upgrade-"))
                    && name.ends_with(".tmp")
                {
                    upgrade_artifacts.push(entry.path().display().to_string());
                }
            }
        }
    }
    upgrade_artifacts.sort();

    let mut items = Vec::new();
    if !legacy_binaries.is_empty() {
        items.push(MigrationItem {
            id: "cli.legacy_binary".to_string(),
            kind: "binary",
            target: legacy_binaries.join(", "),
            auto_applicable: false,
            description: format!(
                "Found legacy `ace-id-cli` binary ({}). Your `aidc` configuration is shared automatically.",
                legacy_binaries.join(", ")
            ),
            command: Some(
                "npm uninstall -g ace-id-cli && npm install -g @tab-gl/aid-cli".to_string(),
            ),
        });
    }

    for dir_str in &legacy_config_dirs {
        let legacy_tokens = Path::new(dir_str).join("tokens.json");
        let has_legacy_tokens = fs::symlink_metadata(&legacy_tokens)
            .map(|m| !m.file_type().is_symlink() && m.file_type().is_file())
            .unwrap_or(false);
        if has_legacy_tokens && !tokens_present {
            items.push(MigrationItem {
                id: "config.copy_legacy_tokens".to_string(),
                kind: "config",
                target: dir_str.clone(),
                auto_applicable: true,
                description: format!(
                    "Copy saved session from {dir_str} into {} (mode 0600, leaving legacy copy intact).",
                    tokens_path.display()
                ),
                command: None,
            });
        } else if has_legacy_tokens {
            items.push(MigrationItem {
                id: "config.legacy_dir_present".to_string(),
                kind: "config",
                target: dir_str.clone(),
                auto_applicable: false,
                description: format!(
                    "Legacy config directory {dir_str} exists alongside active {}. Keeping active session untouched.",
                    tokens_path.display()
                ),
                command: None,
            });
        }
    }

    if aid_json_has_legacy {
        items.push(MigrationItem {
            id: "project.update_sdk_field".to_string(),
            kind: "project",
            target: aid_json.display().to_string(),
            auto_applicable: true,
            description: format!(
                "Update `{CONFIG_FILE}` field `sdk` from `{LEGACY_SDK_PACKAGE}` to `{SDK_PACKAGE}`."
            ),
            command: None,
        });
    }

    if pkg_json_has_legacy {
        let manager = detect_project_in(cwd)
            .ok()
            .and_then(|p| p.package_manager)
            .unwrap_or_else(|| "npm".to_string());
        let cmd = match manager.as_str() {
            "pnpm" => format!("pnpm remove {LEGACY_SDK_PACKAGE} && pnpm add {SDK_PACKAGE}"),
            "yarn" => format!("yarn remove {LEGACY_SDK_PACKAGE} && yarn add {SDK_PACKAGE}"),
            "bun" => format!("bun remove {LEGACY_SDK_PACKAGE} && bun add {SDK_PACKAGE}"),
            _ => format!("npm uninstall {LEGACY_SDK_PACKAGE} && npm install {SDK_PACKAGE}"),
        };
        items.push(MigrationItem {
            id: "sdk.rename_dependency".to_string(),
            kind: "sdk",
            target: pkg_json.display().to_string(),
            auto_applicable: false,
            description: format!(
                "`package.json` depends on legacy `{LEGACY_SDK_PACKAGE}` (renamed to `{SDK_PACKAGE}`)."
            ),
            command: Some(cmd),
        });
    }

    if !upgrade_artifacts.is_empty() {
        items.push(MigrationItem {
            id: "upgrade.leftover_artifacts".to_string(),
            kind: "upgrade",
            target: upgrade_artifacts.join(", "),
            auto_applicable: false,
            description: format!(
                "Found {} leftover upgrade staging/backup file(s) from an interrupted upgrade.",
                upgrade_artifacts.len()
            ),
            command: Some("aid upgrade --rollback".to_string()),
        });
    }

    Ok(MigrationPlan {
        config_dir: config_dir.display().to_string(),
        tokens_present,
        legacy_binaries,
        legacy_config_dirs,
        legacy_sdk_files,
        upgrade_artifacts,
        items,
    })
}

fn apply_plan(config_dir: &Path, cwd: &Path, plan: &MigrationPlan) -> Vec<MigrationAction> {
    let mut actions = Vec::new();
    let mut copied_tokens = false;

    for item in &plan.items {
        if !item.auto_applicable {
            continue;
        }
        match item.id.as_str() {
            "config.copy_legacy_tokens" => {
                if copied_tokens {
                    continue;
                }
                let src = Path::new(&item.target).join("tokens.json");
                let dst = config_dir.join("tokens.json");
                if fs::symlink_metadata(&dst).is_ok() {
                    actions.push(MigrationAction {
                        id: item.id.clone(),
                        applied: false,
                        message: "Skipped because destination tokens.json already exists."
                            .to_string(),
                    });
                    continue;
                }
                match storage::read_to_string_checked(&src) {
                    Ok(Some(raw)) => match storage::write_atomic(
                        &dst,
                        raw.as_bytes(),
                        storage::PRIVATE_FILE_MODE,
                    ) {
                        Ok(()) => {
                            copied_tokens = true;
                            actions.push(MigrationAction {
                                id: item.id.clone(),
                                applied: true,
                                message: format!("Copied legacy tokens.json to {}.", dst.display()),
                            });
                        }
                        Err(err) => actions.push(MigrationAction {
                            id: item.id.clone(),
                            applied: false,
                            message: err.message().to_string(),
                        }),
                    },
                    Ok(None) => actions.push(MigrationAction {
                        id: item.id.clone(),
                        applied: false,
                        message: "Legacy tokens.json disappeared before copy.".to_string(),
                    }),
                    Err(err) => actions.push(MigrationAction {
                        id: item.id.clone(),
                        applied: false,
                        message: err.message().to_string(),
                    }),
                }
            }
            "project.update_sdk_field" => {
                let path = cwd.join(CONFIG_FILE);
                match project_config::read(&path, CONFIG_FILE) {
                    Ok(Some(mut doc)) => {
                        doc.insert("sdk".to_string(), json!(SDK_PACKAGE));
                        match project_config::write(&path, &doc) {
                            Ok(()) => actions.push(MigrationAction {
                                id: item.id.clone(),
                                applied: true,
                                message: format!(
                                    "Updated {CONFIG_FILE} sdk field to `{SDK_PACKAGE}`."
                                ),
                            }),
                            Err(err) => actions.push(MigrationAction {
                                id: item.id.clone(),
                                applied: false,
                                message: err.message().to_string(),
                            }),
                        }
                    }
                    Ok(None) => actions.push(MigrationAction {
                        id: item.id.clone(),
                        applied: false,
                        message: format!("{CONFIG_FILE} no longer exists."),
                    }),
                    Err(err) => actions.push(MigrationAction {
                        id: item.id.clone(),
                        applied: false,
                        message: err.message().to_string(),
                    }),
                }
            }
            _ => {}
        }
    }
    actions
}
