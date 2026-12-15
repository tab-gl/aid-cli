//! Command discovery, interactive menu/dashboard, examples, and context-aware suggestions.

use serde::Serialize;
use serde_json::json;

use crate::auth::token::{self, TokenInspection};
use crate::config::project_config::CONFIG_FILE;
use crate::config::{paths, profiles, project_config, projects};
use crate::error::{AidError, ErrorKind, Result};
use crate::sdk;
use crate::terminal::{
    bold, clear_screen, command_list, dim, info, is_interactive, is_no_interactive, is_quiet,
    json_output, select, show_banner, SelectOption,
};

pub const CATEGORIES: [&str; 7] = [
    "Authentication",
    "Projects",
    "SDK management",
    "API clients",
    "Configuration",
    "Diagnostics",
    "Maintenance",
];

#[derive(Debug, Clone, Serialize)]
pub struct CatalogEntry {
    pub command: &'static str,
    pub category: &'static str,
    pub summary: &'static str,
    pub usage: &'static str,
    pub keywords: &'static [&'static str],
    pub examples: &'static [&'static str],
}

pub const CATALOG: &[CatalogEntry] = &[
    CatalogEntry {
        command: "login",
        category: "Authentication",
        summary: "Sign in to Ace ID using browser OAuth 2.0 + PKCE",
        usage: "aid login",
        keywords: &[
            "auth", "signin", "sign-in", "oauth", "pkce", "token", "session",
        ],
        examples: &["aid login", "aid --profile staging login"],
    },
    CatalogEntry {
        command: "logout",
        category: "Authentication",
        summary: "Delete the saved session tokens for the active profile",
        usage: "aid logout",
        keywords: &["auth", "signout", "sign-out", "revoke", "token", "clear"],
        examples: &["aid logout", "aid --profile staging logout"],
    },
    CatalogEntry {
        command: "whoami",
        category: "Authentication",
        summary: "Display the currently signed-in account",
        usage: "aid whoami [--json]",
        keywords: &["auth", "user", "account", "me", "identity", "email"],
        examples: &["aid whoami", "aid whoami --json"],
    },
    CatalogEntry {
        command: "test-auth",
        category: "Authentication",
        summary: "Verify that the active session is accepted by the issuer",
        usage: "aid test-auth [--json]",
        keywords: &["auth", "verify", "check", "session", "token"],
        examples: &["aid test-auth", "aid test-auth --json"],
    },
    CatalogEntry {
        command: "setup",
        category: "Projects",
        summary: "Detect, configure, and link a project (wizard with --interactive)",
        usage: "aid setup [--interactive] [--name <n>] [--redirect <uri>] [--force] [--recover]",
        keywords: &[
            "init",
            "wizard",
            "configure",
            "bootstrap",
            "onboarding",
            "recover",
        ],
        examples: &[
            "aid setup --interactive",
            "aid setup --name my-app --redirect http://localhost:3000/callback",
            "aid setup --recover --force",
        ],
    },
    CatalogEntry {
        command: "link",
        category: "Projects",
        summary: "Link an existing Ace ID application to the current folder",
        usage: "aid link <app_id> [--client <client_id>] [--force]",
        keywords: &["project", "connect", "aid.json", "app", "relink"],
        examples: &[
            "aid link app_123",
            "aid link app_123 --client cli_456 --force",
        ],
    },
    CatalogEntry {
        command: "sync",
        category: "Projects",
        summary: "Preview or reconcile .aid.json with remote application metadata",
        usage: "aid sync [<app_id>] [--dry-run] [--json]",
        keywords: &["project", "pull", "refresh", "diff", "metadata"],
        examples: &["aid sync --dry-run", "aid sync --json"],
    },
    CatalogEntry {
        command: "project",
        category: "Projects",
        summary: "List, inspect, switch, register, or prune local projects",
        usage: "aid project <list|current|switch|add|remove|prune>",
        keywords: &["workspace", "switch", "current", "list", "stale", "prune"],
        examples: &[
            "aid project list",
            "aid project switch web-app",
            "cd \"$(aid project switch web-app --print-path)\"",
            "aid project prune --dry-run",
        ],
    },
    CatalogEntry {
        command: "apps",
        category: "Projects",
        summary: "Create, list, inspect, update, or delete Ace ID applications",
        usage: "aid apps <list|create|get|update|delete>",
        keywords: &["app", "application", "crud", "list", "create"],
        examples: &[
            "aid apps list --json",
            "aid apps create --name \"Web Portal\"",
        ],
    },
    CatalogEntry {
        command: "sdk",
        category: "SDK management",
        summary: "Inspect, install, pin, unpin, upgrade, or repair the project SDK",
        usage: "aid sdk <status|install|pin|unpin|upgrade|repair>",
        keywords: &[
            "ace-id", "package", "pin", "unpin", "version", "android", "aar", "install",
        ],
        examples: &[
            "aid sdk status",
            "aid sdk install 0.2.5",
            "aid sdk pin 1.1",
            "aid sdk unpin",
            "aid sdk repair",
        ],
    },
    CatalogEntry {
        command: "clients",
        category: "API clients",
        summary: "Create, list, inspect, delete, or rotate OAuth clients",
        usage: "aid clients <list|create|get|delete|rotate-secret>",
        keywords: &["oauth", "client", "secret", "rotate", "redirect", "public"],
        examples: &[
            "aid clients list --json",
            "aid clients create --name web --redirect http://localhost:3000/callback --public",
            "aid clients rotate-secret cli_123",
        ],
    },
    CatalogEntry {
        command: "config",
        category: "Configuration",
        summary: "Show, validate, locate configuration, and manage named profiles",
        usage: "aid config <show|validate|path|profile>",
        keywords: &[
            "settings", "env", "profile", "profiles", "issuer", "proxy", "validate",
        ],
        examples: &[
            "aid config show",
            "aid config validate --json",
            "aid config profile create staging --issuer https://staging.identity.example",
            "aid config profile use staging",
        ],
    },
    CatalogEntry {
        command: "completions",
        category: "Configuration",
        summary: "Generate lightweight shell completion scripts",
        usage: "aid completions <bash|zsh|fish|powershell>",
        keywords: &["shell", "autocomplete", "bash", "zsh", "fish", "powershell"],
        examples: &[
            "aid completions bash > ~/.local/share/bash-completion/completions/aid",
            "aid completions zsh > ~/.zfunc/_aid",
        ],
    },
    CatalogEntry {
        command: "doctor",
        category: "Diagnostics",
        summary: "Run read-only health checks, preview repairs, or apply safe fixes",
        usage: "aid doctor [--offline] [--json] [--fix] [--dry-run] [--report] [--check <cat>]",
        keywords: &[
            "health", "check", "diagnose", "fix", "repair", "preview", "report",
        ],
        examples: &[
            "aid doctor --offline",
            "aid doctor --fix --dry-run",
            "aid doctor --report",
        ],
    },
    CatalogEntry {
        command: "network",
        category: "Diagnostics",
        summary: "Diagnose DNS, proxy routing, TCP, TLS, and API reachability",
        usage: "aid network diagnose [--host <url>] [--timeout <ms>] [--json]",
        keywords: &["dns", "tls", "ssl", "proxy", "tcp", "connectivity", "ping"],
        examples: &[
            "aid network diagnose",
            "aid network diagnose --timeout 3000 --json",
        ],
    },
    CatalogEntry {
        command: "upgrade",
        category: "Maintenance",
        summary: "Check, upgrade (stable/next channel), or roll back the CLI binary",
        usage: "aid upgrade [--check] [--channel stable|next] [--version <v>] [--rollback]",
        keywords: &["update", "channel", "stable", "next", "rollback", "version"],
        examples: &[
            "aid upgrade --check",
            "aid upgrade --channel next --check",
            "aid upgrade --rollback --yes",
        ],
    },
    CatalogEntry {
        command: "migrate",
        category: "Maintenance",
        summary: "Detect and migrate legacy ace-id-cli / ace-id-sdk installations",
        usage: "aid migrate [status|apply] [--dry-run] [--yes] [--json]",
        keywords: &["legacy", "ace-id-cli", "ace-id-sdk", "rename", "upgrade"],
        examples: &["aid migrate status", "aid migrate apply --dry-run"],
    },
    CatalogEntry {
        command: "cache",
        category: "Maintenance",
        summary: "Inspect or clean cached update metadata and temporary files",
        usage: "aid cache <status|clean [--update] [--all] [--dry-run]>",
        keywords: &["clean", "tmp", "disk", "reclaim"],
        examples: &["aid cache status", "aid cache clean --dry-run"],
    },
    CatalogEntry {
        command: "search",
        category: "Maintenance",
        summary: "Search commands, keywords, and workflow examples",
        usage: "aid search <keyword> [--json]",
        keywords: &["find", "lookup", "help", "discover"],
        examples: &["aid search proxy", "aid search pin --json"],
    },
    CatalogEntry {
        command: "examples",
        category: "Maintenance",
        summary: "Display categorized, copy-ready workflow examples",
        usage: "aid examples [topic] [--json]",
        keywords: &["recipes", "guide", "howto", "samples"],
        examples: &["aid examples", "aid examples sdk"],
    },
    CatalogEntry {
        command: "menu",
        category: "Maintenance",
        summary: "Open the categorized command menu / interactive dashboard",
        usage: "aid menu",
        keywords: &["dashboard", "browse", "discover", "interactive"],
        examples: &["aid menu"],
    },
    CatalogEntry {
        command: "suggest",
        category: "Configuration",
        summary: "Print context-aware suggestions for commands, projects, and profiles",
        usage: "aid suggest [tokens...] [--json]",
        keywords: &["complete", "completion", "hint", "autocomplete"],
        examples: &["aid suggest doc", "aid suggest project switch"],
    },
];

pub fn all_command_names() -> Vec<&'static str> {
    let mut names: Vec<&'static str> = CATALOG.iter().map(|e| e.command).collect();
    names.extend(["init", "app", "version", "help"]);
    names
}

/// Find the closest known command within edit distance 2 (for typo hints).
pub fn closest_command(input: &str) -> Option<&'static str> {
    let needle = input.trim().to_ascii_lowercase();
    if needle.is_empty() {
        return None;
    }
    let mut best: Option<(&'static str, usize)> = None;
    for name in all_command_names() {
        let dist = levenshtein(&needle, name);
        let threshold = if needle.len() <= 3 { 1 } else { 2 };
        if dist <= threshold && best.is_none_or(|(_, d)| dist < d) {
            best = Some((name, dist));
        }
    }
    best.map(|(name, _)| name)
}

fn levenshtein(a: &str, b: &str) -> usize {
    let a: Vec<char> = a.chars().collect();
    let b: Vec<char> = b.chars().collect();
    let mut prev: Vec<usize> = (0..=b.len()).collect();
    let mut curr = vec![0usize; b.len() + 1];
    for (i, &ca) in a.iter().enumerate() {
        curr[0] = i + 1;
        for (j, &cb) in b.iter().enumerate() {
            let cost = usize::from(ca != cb);
            curr[j + 1] = (prev[j + 1] + 1).min(curr[j] + 1).min(prev[j] + cost);
        }
        std::mem::swap(&mut prev, &mut curr);
    }
    prev[b.len()]
}

pub fn run_dashboard() -> Result<()> {
    if !is_interactive() || is_no_interactive() || is_quiet() {
        crate::cli::print_help();
        return Ok(());
    }
    clear_screen();
    show_banner(crate::cli::version());
    print_status_strip();
    print_categorized_overview();

    let mut options: Vec<SelectOption> = CATALOG
        .iter()
        .map(|entry| SelectOption::new(format!("aid {}", entry.command), entry.summary))
        .collect();
    options.push(SelectOption::new("Exit", "Close the menu"));

    if let Some(choice) = select("Jump to a command (or Esc to exit)", &options, 0, true)? {
        if let Some(entry) = CATALOG.get(choice) {
            println!("\n  {}  {}", dim("USAGE"), bold(entry.usage));
            println!("  {}\n", entry.summary);
            if !entry.examples.is_empty() {
                println!("  {}", dim("EXAMPLES"));
                for ex in entry.examples {
                    println!("    {ex}");
                }
                println!();
            }
        }
    }
    Ok(())
}

pub fn run_menu(argv: &[String]) -> Result<()> {
    if argv.len() == 1 && matches!(argv[0].as_str(), "--help" | "-h" | "help") {
        println!("Usage: aid menu");
        return Ok(());
    }
    if !argv.is_empty() {
        return Err(AidError::with_kind(ErrorKind::Usage, "Usage: aid menu"));
    }
    if is_interactive() && !is_no_interactive() && !is_quiet() {
        return run_dashboard();
    }
    show_banner(crate::cli::version());
    print_status_strip();
    print_categorized_overview();
    Ok(())
}

fn print_status_strip() {
    let config_dir = paths::config_dir().ok();
    let profile = config_dir
        .as_deref()
        .and_then(profiles::active_name_best_effort)
        .unwrap_or_else(|| profiles::DEFAULT_PROFILE_NAME.to_string());
    let auth_state = paths::tokens_file()
        .ok()
        .map(|p| match token::inspect_from(&p) {
            TokenInspection::Valid(_) => "signed in",
            TokenInspection::Missing => "signed out",
            _ => "session issue",
        })
        .unwrap_or("unknown");
    let project_state = std::env::current_dir()
        .ok()
        .and_then(|cwd| {
            project_config::read(&cwd.join(CONFIG_FILE), CONFIG_FILE)
                .ok()
                .flatten()
        })
        .and_then(|doc| {
            doc.get("app_name")
                .or_else(|| doc.get("app_id"))
                .and_then(|v| v.as_str())
                .map(str::to_string)
        })
        .unwrap_or_else(|| "not linked".to_string());
    println!(
        "  {} {}   {} {}   {} {}\n",
        dim("Profile:"),
        bold(&profile),
        dim("Auth:"),
        bold(auth_state),
        dim("Project:"),
        bold(&project_state)
    );
}

fn print_categorized_overview() {
    for category in CATEGORIES {
        let rows: Vec<(&str, &str)> = CATALOG
            .iter()
            .filter(|e| e.category == category)
            .map(|e| (e.command, e.summary))
            .collect();
        if rows.is_empty() {
            continue;
        }
        println!("  {}", dim(&category.to_uppercase()));
        command_list(&rows);
    }
}

pub fn run_search(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid search <keyword> [--json]";
    let mut terms = Vec::new();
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
            other => terms.push(other.to_ascii_lowercase()),
        }
    }
    if terms.is_empty() {
        return Err(AidError::with_kind(ErrorKind::Usage, usage));
    }

    let query = terms.join(" ");
    let matches: Vec<&CatalogEntry> = CATALOG
        .iter()
        .filter(|entry| {
            let haystack = format!(
                "{} {} {} {} {}",
                entry.command,
                entry.category,
                entry.summary,
                entry.keywords.join(" "),
                entry.examples.join(" ")
            )
            .to_ascii_lowercase();
            terms.iter().all(|term| haystack.contains(term))
        })
        .collect();

    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "query": query,
            "matches": matches,
        }));
        return Ok(());
    }
    if matches.is_empty() {
        info(&format!(
            "No commands matched `{query}`. Try `aid menu` or `aid --help`."
        ));
        return Ok(());
    }
    println!("\n  {}", dim(&format!("MATCHES FOR \"{query}\"")));
    let rows: Vec<(&str, &str)> = matches.iter().map(|e| (e.command, e.summary)).collect();
    command_list(&rows);
    Ok(())
}

pub fn run_examples(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid examples [topic] [--json]";
    let mut topic: Option<String> = None;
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
            other if topic.is_none() => topic = Some(other.to_ascii_lowercase()),
            other => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unexpected argument: {other}\n{usage}"),
                ));
            }
        }
    }

    let filtered: Vec<&CatalogEntry> = CATALOG
        .iter()
        .filter(|entry| match &topic {
            None => true,
            Some(t) => {
                entry.command.to_ascii_lowercase().contains(t)
                    || entry.category.to_ascii_lowercase().contains(t)
                    || entry.keywords.iter().any(|k| k.contains(t.as_str()))
            }
        })
        .collect();

    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "topic": topic,
            "entries": filtered,
        }));
        return Ok(());
    }
    if filtered.is_empty() {
        info(&format!(
            "No examples found for `{}`. Run `aid examples` to see all workflows.",
            topic.as_deref().unwrap_or("")
        ));
        return Ok(());
    }

    for category in CATEGORIES {
        let items: Vec<&&CatalogEntry> =
            filtered.iter().filter(|e| e.category == category).collect();
        if items.is_empty() {
            continue;
        }
        println!("\n  {}", bold(&category.to_uppercase()));
        for entry in items {
            println!("    {}", dim(entry.summary));
            for ex in entry.examples {
                println!("      {ex}");
            }
        }
    }
    println!();
    Ok(())
}

pub fn run_suggest(argv: &[String]) -> Result<()> {
    let mut as_json = false;
    let mut tokens: Vec<&str> = Vec::new();
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("Usage: aid suggest [tokens...] [--json]");
                return Ok(());
            }
            "--json" => as_json = true,
            other => tokens.push(other),
        }
    }

    let (prefix, candidates) = compute_suggestions(&tokens);
    let filtered: Vec<String> = candidates
        .into_iter()
        .filter(|c| {
            c.to_ascii_lowercase()
                .starts_with(&prefix.to_ascii_lowercase())
        })
        .collect();

    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "suggestions": filtered,
        }));
    } else {
        for item in filtered {
            println!("{item}");
        }
    }
    Ok(())
}

fn compute_suggestions(tokens: &[&str]) -> (String, Vec<String>) {
    let strs = |slice: &[&str]| slice.iter().map(|s| (*s).to_string()).collect::<Vec<_>>();
    match tokens {
        [] => (
            String::new(),
            all_command_names()
                .into_iter()
                .map(str::to_string)
                .collect(),
        ),
        [single] => (
            (*single).to_string(),
            all_command_names()
                .into_iter()
                .map(str::to_string)
                .collect(),
        ),
        ["project", sub] => (
            (*sub).to_string(),
            strs(&["list", "current", "switch", "add", "remove", "prune"]),
        ),
        ["project", "switch" | "remove" | "use" | "rm", prefix @ ..] => {
            let p = prefix.last().copied().unwrap_or("");
            let names = projects::load()
                .map(|r| r.projects.into_iter().map(|e| e.name).collect())
                .unwrap_or_default();
            (p.to_string(), names)
        }
        ["config", sub] => (
            (*sub).to_string(),
            strs(&["show", "validate", "path", "profile"]),
        ),
        ["config", "profile", sub] => (
            (*sub).to_string(),
            strs(&["list", "create", "use", "delete", "current", "show"]),
        ),
        ["config", "profile", "use" | "delete" | "show", prefix @ ..] => {
            let p = prefix.last().copied().unwrap_or("");
            let mut names = vec!["default".to_string()];
            if let Ok(store) = profiles::load() {
                names.extend(store.profiles.into_keys());
            }
            (p.to_string(), names)
        }
        ["sdk", sub] => (
            (*sub).to_string(),
            strs(&[
                "status", "install", "pin", "unpin", "upgrade", "update", "repair",
            ]),
        ),
        ["sdk", "install" | "pin", prefix @ ..] => {
            let p = prefix.last().copied().unwrap_or("");
            let mut versions = vec![sdk::install::ANDROID_SDK_RELEASE.to_string()];
            if let Ok(cwd) = std::env::current_dir() {
                if let Ok(st) = sdk::inspect_status(&cwd) {
                    if let Some(v) = st.installed_version {
                        if !versions.contains(&v) {
                            versions.push(v);
                        }
                    }
                    if let Some(v) = st.pinned_version {
                        if !versions.contains(&v) {
                            versions.push(v);
                        }
                    }
                }
            }
            (p.to_string(), versions)
        }
        ["doctor", "--check", prefix @ ..] => (
            prefix.last().copied().unwrap_or("").to_string(),
            crate::doctor::Category::ALL
                .iter()
                .map(|c| c.as_str().to_string())
                .collect(),
        ),
        ["network", sub] => ((*sub).to_string(), strs(&["diagnose"])),
        ["migrate", sub] => ((*sub).to_string(), strs(&["status", "apply"])),
        ["cache", sub] => ((*sub).to_string(), strs(&["status", "clean"])),
        ["completions", sub] => (
            (*sub).to_string(),
            strs(&["bash", "zsh", "fish", "powershell"]),
        ),
        ["upgrade", "--channel", prefix @ ..] => (
            prefix.last().copied().unwrap_or("").to_string(),
            strs(&["stable", "next"]),
        ),
        _ => (String::new(), Vec::new()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_close_command_typos() {
        assert_eq!(closest_command("doctr"), Some("doctor"));
        assert_eq!(closest_command("logni"), Some("login"));
        assert_eq!(closest_command("upgarde"), Some("upgrade"));
        assert_eq!(closest_command("definitely-not-a-command"), None);
    }

    #[test]
    fn suggests_subcommands_and_channels() {
        let (_, cmds) = compute_suggestions(&["sdk", ""]);
        assert!(cmds.contains(&"pin".to_string()));
        assert!(cmds.contains(&"unpin".to_string()));
        let (_, channels) = compute_suggestions(&["upgrade", "--channel", ""]);
        assert_eq!(channels, vec!["stable".to_string(), "next".to_string()]);
    }
}
