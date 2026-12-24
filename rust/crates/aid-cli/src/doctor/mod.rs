//! Modular environment, configuration, auth, network, project and SDK diagnostics.
//!
//! `aid doctor` is strictly read-only by default: without `--fix` it never
//! creates directories, adjusts permissions, writes caches, refreshes tokens,
//! or clears stored sessions.

pub mod checks;
pub mod engine;
pub mod repair;
pub mod report;

use std::collections::BTreeMap;
use std::path::PathBuf;

use serde::Serialize;
use serde_json::{Map, Value};

use crate::cli::args::{self, flag, multi};
use crate::config::{paths, Config};
use crate::error::{AidError, Result};
use crate::terminal::{command_list, show_banner, usage};

pub const SCHEMA_VERSION: u32 = 1;

pub const USAGE: &str =
    "Usage: aid doctor [--verbose] [--json] [--fix] [--dry-run] [--yes] [--offline] [--report] [--check <category>...]";

const OPTIONS: [args::Opt; 9] = [
    flag("verbose", None),
    flag("json", None),
    flag("fix", None),
    flag("dry-run", None),
    flag("yes", Some('y')),
    flag("offline", None),
    flag("report", None),
    multi("check", None),
    flag("help", Some('h')),
];

/// Canonical diagnostic category.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Category {
    Environment,
    Installation,
    Auth,
    Network,
    Project,
    Sdk,
    Filesystem,
    Configuration,
    Updates,
}

impl Category {
    pub const ALL: [Category; 9] = [
        Category::Environment,
        Category::Installation,
        Category::Auth,
        Category::Network,
        Category::Project,
        Category::Sdk,
        Category::Filesystem,
        Category::Configuration,
        Category::Updates,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Environment => "environment",
            Self::Installation => "installation",
            Self::Auth => "auth",
            Self::Network => "network",
            Self::Project => "project",
            Self::Sdk => "sdk",
            Self::Filesystem => "filesystem",
            Self::Configuration => "configuration",
            Self::Updates => "updates",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Environment => "Environment",
            Self::Installation => "Installation",
            Self::Auth => "Authentication",
            Self::Network => "Network",
            Self::Project => "Project",
            Self::Sdk => "SDK",
            Self::Filesystem => "Filesystem",
            Self::Configuration => "Configuration",
            Self::Updates => "Updates",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "environment" | "env" => Some(Self::Environment),
            "installation" | "install" => Some(Self::Installation),
            "auth" | "authentication" => Some(Self::Auth),
            "network" | "net" => Some(Self::Network),
            "project" => Some(Self::Project),
            "sdk" => Some(Self::Sdk),
            "filesystem" | "fs" => Some(Self::Filesystem),
            "configuration" | "config" => Some(Self::Configuration),
            "updates" | "update" => Some(Self::Updates),
            _ => None,
        }
    }

    pub fn valid_list() -> String {
        Self::ALL
            .iter()
            .map(|c| c.as_str())
            .collect::<Vec<_>>()
            .join(", ")
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Status {
    Pass,
    Warning,
    Fail,
    Skipped,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Severity {
    Info,
    Warning,
    Error,
}

#[derive(Debug, Clone, Serialize)]
pub struct CheckResult {
    pub id: String,
    pub category: Category,
    pub title: String,
    pub status: Status,
    pub severity: Severity,
    pub message: String,
    #[serde(skip_serializing_if = "Map::is_empty")]
    pub evidence: Map<String, Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remediation: Option<String>,
    pub repairable: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub repair_id: Option<String>,
}

impl CheckResult {
    pub fn pass(
        id: impl Into<String>,
        category: Category,
        title: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self {
            id: id.into(),
            category,
            title: title.into(),
            status: Status::Pass,
            severity: Severity::Info,
            message: message.into(),
            evidence: Map::new(),
            remediation: None,
            repairable: false,
            repair_id: None,
        }
    }

    pub fn warning(
        id: impl Into<String>,
        category: Category,
        title: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self {
            id: id.into(),
            category,
            title: title.into(),
            status: Status::Warning,
            severity: Severity::Warning,
            message: message.into(),
            evidence: Map::new(),
            remediation: None,
            repairable: false,
            repair_id: None,
        }
    }

    pub fn fail(
        id: impl Into<String>,
        category: Category,
        title: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self {
            id: id.into(),
            category,
            title: title.into(),
            status: Status::Fail,
            severity: Severity::Error,
            message: message.into(),
            evidence: Map::new(),
            remediation: None,
            repairable: false,
            repair_id: None,
        }
    }

    pub fn skipped(
        id: impl Into<String>,
        category: Category,
        title: impl Into<String>,
        message: impl Into<String>,
    ) -> Self {
        Self {
            id: id.into(),
            category,
            title: title.into(),
            status: Status::Skipped,
            severity: Severity::Info,
            message: message.into(),
            evidence: Map::new(),
            remediation: None,
            repairable: false,
            repair_id: None,
        }
    }

    pub fn with_evidence(mut self, key: impl Into<String>, value: impl Into<Value>) -> Self {
        self.evidence.insert(key.into(), value.into());
        self
    }

    pub fn with_remediation(mut self, text: impl Into<String>) -> Self {
        self.remediation = Some(text.into());
        self
    }

    pub fn with_repair(mut self, repair_id: impl Into<String>) -> Self {
        self.repairable = true;
        self.repair_id = Some(repair_id.into());
        self
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct PlannedRepair {
    pub repair_id: String,
    pub check_id: String,
    pub target: String,
    pub action: String,
    pub summary: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct RepairResult {
    pub repair_id: String,
    pub check_id: String,
    pub applied: bool,
    pub message: String,
}

#[derive(Debug, Clone, Default, Serialize)]
pub struct Summary {
    pub total: usize,
    pub passed: usize,
    pub warnings: usize,
    pub failed: usize,
    pub skipped: usize,
}

impl Summary {
    pub fn from_checks(checks: &[CheckResult]) -> Self {
        let mut summary = Self {
            total: checks.len(),
            ..Self::default()
        };
        for check in checks {
            match check.status {
                Status::Pass => summary.passed += 1,
                Status::Warning => summary.warnings += 1,
                Status::Fail => summary.failed += 1,
                Status::Skipped => summary.skipped += 1,
            }
        }
        summary
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct DoctorReport {
    pub schema_version: u32,
    pub cli_version: String,
    pub generated_at: String,
    pub offline: bool,
    pub dry_run: bool,
    pub profile: String,
    pub categories: Vec<Category>,
    pub summary: Summary,
    pub checks: Vec<CheckResult>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub planned_repairs: Vec<PlannedRepair>,
    pub repairs: Vec<RepairResult>,
}

impl DoctorReport {
    pub fn has_errors(&self) -> bool {
        self.summary.failed > 0 || self.checks.iter().any(|c| c.severity == Severity::Error)
    }
}

#[derive(Debug, Clone)]
pub struct DoctorOptions {
    pub verbose: bool,
    pub json: bool,
    pub fix: bool,
    pub dry_run: bool,
    pub assume_yes: bool,
    pub offline: bool,
    pub report: bool,
    pub categories: Vec<Category>,
}

/// Shared read-only context supplied to every diagnostic check.
pub struct DoctorContext {
    pub cwd: PathBuf,
    pub config_dir: std::result::Result<PathBuf, String>,
    pub config: std::result::Result<Config, String>,
    pub offline: bool,
    pub env_snapshot: BTreeMap<String, String>,
}

impl DoctorContext {
    pub fn from_process(offline: bool) -> Result<Self> {
        let cwd = std::env::current_dir()
            .map_err(|err| AidError::new(format!("Could not inspect project directory: {err}")))?;
        let config_dir = paths::config_dir().map_err(|err| err.message().to_string());
        let config = Config::from_env().map_err(|err| err.message().to_string());
        let env_snapshot: BTreeMap<String, String> = std::env::vars().collect();
        Ok(Self {
            cwd,
            config_dir,
            config,
            offline,
            env_snapshot,
        })
    }

    pub fn env(&self, key: &str) -> Option<&str> {
        self.env_snapshot.get(key).map(String::as_str)
    }

    pub fn active_profile(&self) -> Option<String> {
        let dir = self.config_dir.as_ref().ok()?;
        crate::config::profiles::active_name_best_effort(dir)
    }

    pub fn tokens_file(&self) -> Option<PathBuf> {
        let dir = self.config_dir.as_ref().ok()?;
        let active = crate::config::profiles::active_name_best_effort(dir);
        Some(crate::config::profiles::tokens_file_for(
            dir,
            active.as_deref(),
        ))
    }

    pub fn update_cache_file(&self) -> Option<PathBuf> {
        self.config_dir
            .as_ref()
            .ok()
            .map(|d| d.join(crate::update::CACHE_FILE))
    }
}

/// CLI entrypoint for `aid doctor`.
pub fn run(argv: &[String]) -> Result<()> {
    let parsed = args::parse(argv, &OPTIONS).map_err(|_| AidError::new(USAGE))?;
    if parsed.flag("help") {
        print_help();
        return Ok(());
    }
    if !parsed.positionals().is_empty() {
        return Err(AidError::new(USAGE));
    }

    let categories = resolve_categories(&parsed.values("check"))?;
    let options = DoctorOptions {
        verbose: parsed.flag("verbose") || crate::terminal::is_verbose(),
        json: parsed.flag("json"),
        fix: parsed.flag("fix"),
        dry_run: parsed.flag("dry-run"),
        assume_yes: parsed.flag("yes"),
        offline: parsed.flag("offline"),
        report: parsed.flag("report"),
        categories,
    };

    let ctx = DoctorContext::from_process(options.offline)?;
    let report = engine::run(&ctx, &options);

    if options.json {
        report::print_json(&report);
    } else if options.report {
        report::print_copyable_report(&report);
    } else {
        report::print_human(&report, options.verbose);
    }

    if report.has_errors() {
        Err(AidError::silent())
    } else {
        Ok(())
    }
}

fn resolve_categories(raw_values: &[String]) -> Result<Vec<Category>> {
    if raw_values.is_empty() {
        return Ok(Category::ALL.to_vec());
    }
    let mut selected = Vec::new();
    for entry in raw_values {
        for part in entry.split(',') {
            let trimmed = part.trim();
            if trimmed.is_empty() {
                continue;
            }
            let category = Category::parse(trimmed).ok_or_else(|| {
                AidError::new(format!(
                    "Unknown doctor category: {trimmed}. Valid categories: {}.",
                    Category::valid_list()
                ))
            })?;
            if !selected.contains(&category) {
                selected.push(category);
            }
        }
    }
    if selected.is_empty() {
        return Err(AidError::new(format!(
            "No valid doctor categories supplied. Valid categories: {}.",
            Category::valid_list()
        )));
    }
    Ok(selected)
}

pub fn print_help() {
    crate::terminal::clear_screen();
    show_banner(crate::cli::version());
    usage(
        "
USAGE

  aid doctor [options]

Inspect environment, installation, authentication, network, project, SDK,
filesystem, configuration, and update health. Read-only by default.

OPTIONS
",
    );
    command_list(&[
        ("--verbose", "Show detailed evidence for every check"),
        ("--json", "Emit machine-readable JSON (schema_version: 1)"),
        ("--fix", "Apply safe, reversible local repairs"),
        (
            "--dry-run",
            "Preview planned repairs without modifying files",
        ),
        ("-y, --yes", "Apply planned repairs without prompting"),
        ("--report", "Print a secret-safe Markdown diagnostic report"),
        ("--offline", "Skip checks that require network access"),
        (
            "--check <category>",
            "Run only one or more categories (repeatable or comma-separated)",
        ),
        ("-h, --help", "Show this message"),
    ]);
    usage(&format!("CATEGORIES\n\n  {}", Category::valid_list()));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn categories_parse_and_deduplicate() {
        let resolved =
            resolve_categories(&["auth,network".to_string(), "auth".to_string()]).unwrap();
        assert_eq!(resolved, vec![Category::Auth, Category::Network]);
    }

    #[test]
    fn unknown_category_is_rejected() {
        let err = resolve_categories(&["bogus".to_string()]).unwrap_err();
        assert!(err.message().contains("Unknown doctor category: bogus"));
    }

    #[test]
    fn default_selects_all_nine_categories() {
        let resolved = resolve_categories(&[]).unwrap();
        assert_eq!(resolved.len(), 9);
    }

    #[test]
    fn warnings_alone_do_not_trigger_error_exit() {
        let checks = vec![
            CheckResult::pass("a", Category::Environment, "A", "ok"),
            CheckResult::warning("b", Category::Auth, "B", "not signed in"),
            CheckResult::skipped("c", Category::Network, "C", "offline"),
        ];
        let report = DoctorReport {
            schema_version: SCHEMA_VERSION,
            cli_version: "2.1.0".to_string(),
            generated_at: "2026-12-15T00:00:00.000Z".to_string(),
            offline: true,
            dry_run: false,
            profile: "default".to_string(),
            categories: vec![Category::Environment, Category::Auth, Category::Network],
            summary: Summary::from_checks(&checks),
            checks,
            planned_repairs: Vec::new(),
            repairs: Vec::new(),
        };
        assert!(!report.has_errors());
        assert_eq!(report.summary.passed, 1);
        assert_eq!(report.summary.warnings, 1);
        assert_eq!(report.summary.skipped, 1);
        assert_eq!(report.summary.failed, 0);
    }
}
