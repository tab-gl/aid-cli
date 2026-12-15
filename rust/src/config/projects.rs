//! Local project registry for `aid project <list|current|switch|add|remove|prune>`.
//!
//! Stored in `<config_dir>/projects.json` (private mode `0600`, atomic writes,
//! symlink-refused reads). Stores only non-secret workspace metadata.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::config::project_config::CONFIG_FILE;
use crate::config::{paths, project_config, storage};
use crate::error::{AidError, ErrorKind, Result};
use crate::util;

pub const PROJECTS_FILE: &str = "projects.json";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProjectEntry {
    pub name: String,
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub client_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub issuer: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub framework: Option<String>,
    pub updated_at: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProjectRegistry {
    #[serde(default)]
    pub active: Option<String>,
    #[serde(default)]
    pub projects: Vec<ProjectEntry>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ProjectHealth {
    Ok,
    MissingDir,
    MissingConfig,
    InvalidConfig,
    IssuerMismatch,
}

impl ProjectHealth {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Ok => "ok",
            Self::MissingDir => "missing_dir",
            Self::MissingConfig => "missing_config",
            Self::InvalidConfig => "invalid_config",
            Self::IssuerMismatch => "issuer_mismatch",
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct ValidatedProject {
    pub entry: ProjectEntry,
    pub health: ProjectHealth,
    pub active: bool,
    pub detail: String,
}

pub fn registry_path(config_dir: &Path) -> PathBuf {
    config_dir.join(PROJECTS_FILE)
}

pub fn load_from(config_dir: &Path) -> Result<ProjectRegistry> {
    let path = registry_path(config_dir);
    let Some(raw) = storage::read_to_string_checked(&path)? else {
        return Ok(ProjectRegistry::default());
    };
    serde_json::from_str::<ProjectRegistry>(&raw).map_err(|_| {
        AidError::with_kind(
            ErrorKind::InvalidJson,
            format!("{PROJECTS_FILE} contains invalid JSON."),
        )
    })
}

pub fn load() -> Result<ProjectRegistry> {
    load_from(&paths::config_dir()?)
}

pub fn save_to(config_dir: &Path, registry: &ProjectRegistry) -> Result<()> {
    let value = serde_json::to_value(registry)?;
    storage::write_json_atomic(
        &registry_path(config_dir),
        &value,
        true,
        storage::PRIVATE_FILE_MODE,
    )
}

pub fn save(registry: &ProjectRegistry) -> Result<()> {
    save_to(&paths::config_dir()?, registry)
}

pub fn canonical_string(path: &Path) -> String {
    path.canonicalize()
        .unwrap_or_else(|_| paths::normalize_lexically(path))
        .display()
        .to_string()
}

pub fn entry_from_dir(
    dir: &Path,
    custom_name: Option<&str>,
    doc: &Map<String, Value>,
) -> ProjectEntry {
    let abs = canonical_string(dir);
    let default_name = doc
        .get("app_name")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .map(str::to_string)
        .or_else(|| {
            dir.file_name()
                .and_then(|n| n.to_str())
                .map(str::to_string)
        })
        .unwrap_or_else(|| abs.clone());
    let name = custom_name
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or(default_name);
    let str_field = |k: &str| {
        doc.get(k)
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string)
    };
    ProjectEntry {
        name,
        path: abs,
        app_id: str_field("app_id"),
        client_id: str_field("client_id"),
        issuer: str_field("issuer"),
        framework: str_field("framework").or_else(|| str_field("project_type")),
        updated_at: util::now_iso8601(),
    }
}

pub fn upsert(registry: &mut ProjectRegistry, entry: ProjectEntry, set_active: bool) {
    let path_key = entry.path.clone();
    if let Some(existing) = registry.projects.iter_mut().find(|p| p.path == path_key) {
        *existing = entry;
    } else {
        registry.projects.push(entry);
    }
    if set_active {
        registry.active = Some(path_key);
    }
}

/// Best-effort registration called after `aid link` or `aid setup` writes `.aid.json`.
pub fn register_best_effort(dir: &Path, doc: &Map<String, Value>) {
    let Ok(config_dir) = paths::config_dir() else {
        return;
    };
    let mut registry = load_from(&config_dir).unwrap_or_default();
    let entry = entry_from_dir(dir, None, doc);
    upsert(&mut registry, entry, true);
    let _ = save_to(&config_dir, &registry);
}

/// Validate a registered project entry against the filesystem and active issuer.
pub fn validate_entry(
    entry: &ProjectEntry,
    active_path: Option<&str>,
    active_issuer: Option<&str>,
) -> ValidatedProject {
    let path = Path::new(&entry.path);
    let active = active_path == Some(entry.path.as_str());
    let (health, detail) = if !path.is_dir() {
        (
            ProjectHealth::MissingDir,
            "Project directory no longer exists.".to_string(),
        )
    } else {
        let cfg = path.join(CONFIG_FILE);
        match project_config::read(&cfg, CONFIG_FILE) {
            Ok(None) => (
                ProjectHealth::MissingConfig,
                format!(
                    "{CONFIG_FILE} is missing. Run `aid link <app_id>` or `aid project prune`."
                ),
            ),
            Err(err) => (
                ProjectHealth::InvalidConfig,
                format!(
                    "{CONFIG_FILE} could not be read: {}. Repair or relink with `aid link <app_id> --force`.",
                    err.message()
                ),
            ),
            Ok(Some(doc)) => {
                let has_app = doc
                    .get("app_id")
                    .and_then(Value::as_str)
                    .is_some_and(|s| !s.trim().is_empty());
                if !has_app {
                    (
                        ProjectHealth::InvalidConfig,
                        format!("{CONFIG_FILE} is missing `app_id`."),
                    )
                } else {
                    let doc_issuer = doc.get("issuer").and_then(Value::as_str);
                    if let (Some(want), Some(got)) = (active_issuer, doc_issuer) {
                        if want.trim_end_matches('/') != got.trim_end_matches('/') {
                            return ValidatedProject {
                                entry: entry.clone(),
                                health: ProjectHealth::IssuerMismatch,
                                active,
                                detail: format!(
                                    "Linked to {got}, but active issuer is {want}."
                                ),
                            };
                        }
                    }
                    (ProjectHealth::Ok, "Valid project link.".to_string())
                }
            }
        }
    };
    ValidatedProject {
        entry: entry.clone(),
        health,
        active,
        detail,
    }
}

/// Find a registered project index by exact path, canonical path, or name.
pub fn find_index(registry: &ProjectRegistry, query: &str) -> Option<usize> {
    if let Some(pos) = registry.projects.iter().position(|p| p.path == query) {
        return Some(pos);
    }
    let query_canon = canonical_string(Path::new(query));
    if let Some(pos) = registry.projects.iter().position(|p| p.path == query_canon) {
        return Some(pos);
    }
    registry
        .projects
        .iter()
        .position(|p| p.name.eq_ignore_ascii_case(query))
}
