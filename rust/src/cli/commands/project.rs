//! `aid project` — manage and switch between registered Ace ID projects.

use std::path::PathBuf;

use serde_json::json;

use crate::config::project_config::CONFIG_FILE;
use crate::config::projects::{
    self, canonical_string, entry_from_dir, find_index, upsert, validate_entry, ProjectHealth,
};
use crate::config::{project_config, Config};
use crate::error::{AidError, ErrorKind, Result};
use crate::terminal::{bold, dim, fields, info, json_output, success, table, warn};

const USAGE: &str = "Usage: aid project <list|current|switch|add|remove|prune> [options]";

pub fn run(argv: &[String]) -> Result<()> {
    let Some(first) = argv.first().map(String::as_str) else {
        print_help();
        return Err(AidError::with_kind(ErrorKind::Usage, USAGE));
    };
    if matches!(first, "--help" | "-h" | "help") {
        print_help();
        return Ok(());
    }
    let rest = &argv[1..];
    match first {
        "list" | "ls" => run_list(rest),
        "current" => run_current(rest),
        "switch" | "use" => run_switch(rest),
        "add" => run_add(rest),
        "remove" | "rm" => run_remove(rest),
        "prune" => run_prune(rest),
        other => Err(AidError::with_kind(
            ErrorKind::Usage,
            format!("Unknown project subcommand: {other}\n{USAGE}"),
        )),
    }
}

fn print_help() {
    println!(
        "\
{USAGE}

SUBCOMMANDS
  list [--json]                              List registered projects and link health
  current [--json]                           Show the active or current-directory project
  switch <name|path> [--print-path] [--json] Validate and switch the active project
  add [path] [--name <name>] [--json]        Register a project folder containing .aid.json
  remove <name|path> [--json]                Remove a project from the local registry
  prune [--dry-run] [--json]                 Remove stale/missing entries from the registry"
    );
}

fn active_issuer() -> Option<String> {
    Config::from_env().ok().map(|c| c.issuer)
}

fn run_list(argv: &[String]) -> Result<()> {
    let mut as_json = false;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("Usage: aid project list [--json]");
                return Ok(());
            }
            "--json" => as_json = true,
            other => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unknown flag: {other}\nUsage: aid project list [--json]"),
                ));
            }
        }
    }
    let registry = projects::load()?;
    let issuer = active_issuer();
    let validated: Vec<_> = registry
        .projects
        .iter()
        .map(|entry| validate_entry(entry, registry.active.as_deref(), issuer.as_deref()))
        .collect();

    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "active": registry.active,
            "projects": validated,
        }));
        return Ok(());
    }

    if validated.is_empty() {
        info(
            "No projects registered yet. Run `aid setup`, `aid link <app_id>`, or `aid project add`.",
        );
        return Ok(());
    }

    let rows: Vec<Vec<String>> = validated
        .iter()
        .map(|v| {
            let name = if v.active {
                format!("* {}", v.entry.name)
            } else {
                v.entry.name.clone()
            };
            vec![
                name,
                v.entry.app_id.clone().unwrap_or_else(|| "—".to_string()),
                v.health.as_str().to_string(),
                v.entry.path.clone(),
            ]
        })
        .collect();
    table(&["NAME", "APP ID", "STATUS", "PATH"], &rows);
    let stale = validated
        .iter()
        .filter(|v| v.health != ProjectHealth::Ok)
        .count();
    if stale > 0 {
        warn(&format!(
            "{stale} project link(s) need attention. Run `aid project prune` to remove missing links."
        ));
    }
    Ok(())
}

fn run_current(argv: &[String]) -> Result<()> {
    let mut as_json = false;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("Usage: aid project current [--json]");
                return Ok(());
            }
            "--json" => as_json = true,
            other => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unknown flag: {other}\nUsage: aid project current [--json]"),
                ));
            }
        }
    }

    let cwd = std::env::current_dir()
        .map_err(|err| AidError::new(format!("Could not inspect project directory: {err}")))?;
    let issuer = active_issuer();
    let cwd_cfg = cwd.join(CONFIG_FILE);

    if let Ok(Some(doc)) = project_config::read(&cwd_cfg, CONFIG_FILE) {
        let entry = entry_from_dir(&cwd, None, &doc);
        let validated = validate_entry(&entry, Some(&entry.path), issuer.as_deref());
        if as_json {
            json_output(&json!({
                "schema_version": 1,
                "source": "cwd",
                "project": validated,
            }));
            return Ok(());
        }
        fields(&[
            ("Project", Some(entry.name)),
            ("Source", Some("current directory".to_string())),
            ("App ID", entry.app_id),
            ("Client ID", entry.client_id),
            ("Issuer", entry.issuer),
            ("Status", Some(validated.health.as_str().to_string())),
            ("Path", Some(entry.path)),
        ]);
        return Ok(());
    }

    let registry = projects::load()?;
    if let Some(active) = &registry.active {
        if let Some(entry) = registry.projects.iter().find(|p| &p.path == active) {
            let validated = validate_entry(entry, Some(active), issuer.as_deref());
            if as_json {
                json_output(&json!({
                    "schema_version": 1,
                    "source": "registry",
                    "project": validated,
                }));
                return Ok(());
            }
            fields(&[
                ("Project", Some(entry.name.clone())),
                ("Source", Some("active registry entry".to_string())),
                ("App ID", entry.app_id.clone()),
                ("Client ID", entry.client_id.clone()),
                ("Issuer", entry.issuer.clone()),
                ("Status", Some(validated.health.as_str().to_string())),
                ("Path", Some(entry.path.clone())),
            ]);
            if validated.health != ProjectHealth::Ok {
                warn(&validated.detail);
            }
            return Ok(());
        }
    }

    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "source": "none",
            "project": null,
        }));
    } else {
        info("No linked project in this directory and no active project selected.");
    }
    Ok(())
}

fn run_add(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid project add [path] [--name <name>] [--json]";
    let mut target: Option<String> = None;
    let mut name: Option<String> = None;
    let mut as_json = false;
    let mut i = 0;
    while i < argv.len() {
        match argv[i].as_str() {
            "--help" | "-h" => {
                println!("{usage}");
                return Ok(());
            }
            "--json" => as_json = true,
            "--name" | "-n" => {
                let Some(val) = argv.get(i + 1) else {
                    return Err(AidError::with_kind(
                        ErrorKind::Usage,
                        format!("--name requires a value.\n{usage}"),
                    ));
                };
                name = Some(val.clone());
                i += 1;
            }
            other if other.starts_with('-') => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unknown flag: {other}\n{usage}"),
                ));
            }
            other if target.is_none() => target = Some(other.to_string()),
            other => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unexpected argument: {other}\n{usage}"),
                ));
            }
        }
        i += 1;
    }

    let dir = match target {
        Some(p) => PathBuf::from(p),
        None => std::env::current_dir()
            .map_err(|err| AidError::new(format!("Could not inspect project directory: {err}")))?,
    };
    if !dir.is_dir() {
        return Err(AidError::with_kind(
            ErrorKind::NotFound,
            format!("Project directory does not exist: {}", dir.display()),
        ));
    }
    let cfg = dir.join(CONFIG_FILE);
    let Some(doc) = project_config::read(&cfg, CONFIG_FILE)? else {
        return Err(AidError::with_kind(
            ErrorKind::ProjectNotLinked,
            format!("No {CONFIG_FILE} found in {}.", dir.display()),
        ));
    };
    let entry = entry_from_dir(&dir, name.as_deref(), &doc);
    let mut registry = projects::load()?;
    upsert(&mut registry, entry.clone(), true);
    projects::save(&registry)?;

    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "added": entry,
        }));
    } else {
        success(&format!(
            "Registered project {} ({}).",
            bold(&entry.name),
            entry.path
        ));
    }
    Ok(())
}

fn run_switch(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid project switch <name|path> [--print-path] [--force] [--json]";
    let mut query: Option<String> = None;
    let mut print_path = false;
    let mut force = false;
    let mut as_json = false;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("{usage}");
                return Ok(());
            }
            "--print-path" => print_path = true,
            "--force" | "-f" => force = true,
            "--json" => as_json = true,
            other if other.starts_with('-') => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unknown flag: {other}\n{usage}"),
                ));
            }
            other if query.is_none() => query = Some(other.to_string()),
            other => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unexpected argument: {other}\n{usage}"),
                ));
            }
        }
    }
    let Some(query) = query else {
        return Err(AidError::with_kind(ErrorKind::Usage, usage));
    };

    let mut registry = projects::load()?;
    let Some(idx) = find_index(&registry, &query) else {
        return Err(AidError::with_kind(
            ErrorKind::NotFound,
            format!(
                "No registered project matching `{query}`. Run `aid project list` or `aid project add <path>`."
            ),
        ));
    };
    let entry = registry.projects[idx].clone();
    let issuer = active_issuer();
    let validated = validate_entry(&entry, Some(&entry.path), issuer.as_deref());
    if matches!(
        validated.health,
        ProjectHealth::MissingDir | ProjectHealth::MissingConfig | ProjectHealth::InvalidConfig
    ) && !force
    {
        return Err(AidError::with_kind(
            ErrorKind::ProjectNotLinked,
            format!(
                "Cannot switch to `{}` ({}): {} Run `aid project prune` or pass --force.",
                entry.name,
                validated.health.as_str(),
                validated.detail
            ),
        ));
    }

    registry.active = Some(canonical_string(PathBuf::from(&entry.path).as_path()));
    projects::save(&registry)?;

    if print_path {
        println!("{}", entry.path);
        return Ok(());
    }
    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "active": entry.path,
            "project": validated,
        }));
        return Ok(());
    }
    success(&format!("Active project set to {}.", bold(&entry.name)));
    if validated.health == ProjectHealth::IssuerMismatch {
        warn(&validated.detail);
    }
    println!("  {} cd \"{}\"", dim("Shell:"), entry.path);
    Ok(())
}

fn run_remove(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid project remove <name|path> [--json]";
    let mut query: Option<String> = None;
    let mut as_json = false;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("{usage}");
                return Ok(());
            }
            "--json" => as_json = true,
            other if other.starts_with('-') => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unknown flag: {other}\n{usage}"),
                ));
            }
            other if query.is_none() => query = Some(other.to_string()),
            other => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unexpected argument: {other}\n{usage}"),
                ));
            }
        }
    }
    let Some(query) = query else {
        return Err(AidError::with_kind(ErrorKind::Usage, usage));
    };
    let mut registry = projects::load()?;
    let Some(idx) = find_index(&registry, &query) else {
        return Err(AidError::with_kind(
            ErrorKind::NotFound,
            format!("No registered project matching `{query}`."),
        ));
    };
    let removed = registry.projects.remove(idx);
    if registry.active.as_deref() == Some(removed.path.as_str()) {
        registry.active = None;
    }
    projects::save(&registry)?;
    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "removed": removed,
        }));
    } else {
        success(&format!("Removed {} from project registry.", removed.name));
    }
    Ok(())
}

fn run_prune(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid project prune [--dry-run] [--json]";
    let mut dry_run = false;
    let mut as_json = false;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("{usage}");
                return Ok(());
            }
            "--dry-run" => dry_run = true,
            "--json" => as_json = true,
            other => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unknown flag: {other}\n{usage}"),
                ));
            }
        }
    }
    let mut registry = projects::load()?;
    let mut removed = Vec::new();
    let mut kept = Vec::new();
    for entry in registry.projects.drain(..) {
        let v = validate_entry(&entry, None, None);
        if matches!(
            v.health,
            ProjectHealth::MissingDir | ProjectHealth::MissingConfig
        ) {
            removed.push(entry);
        } else {
            kept.push(entry);
        }
    }
    if !dry_run && !removed.is_empty() {
        registry.projects = kept;
        if let Some(active) = &registry.active {
            if !registry.projects.iter().any(|p| &p.path == active) {
                registry.active = None;
            }
        }
        projects::save(&registry)?;
    }
    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "dry_run": dry_run,
            "removed": removed,
        }));
    } else if removed.is_empty() {
        success("All registered projects are present on disk.");
    } else if dry_run {
        info(&format!(
            "Would remove {} stale project entry/entries (dry run).",
            removed.len()
        ));
    } else {
        success(&format!(
            "Removed {} stale project entry/entries.",
            removed.len()
        ));
    }
    Ok(())
}
