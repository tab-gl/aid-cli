//! Command-line surface: chaining, aliases, global flags, help and dispatch.

pub mod args;
pub mod commands;

use crate::config::profiles;
use crate::error::{AidError, ErrorKind, Result};
use crate::terminal::{self, command_list, UiOptions};

/// Binary aliases accepted as the first token of a command chain.
pub const ALIASES: [&str; 3] = ["aid", "ace-id", "aidc"];

/// CLI version reported by `--version`.
pub fn version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}

struct GlobalParse {
    ui: UiOptions,
    profile: Option<String>,
    rest: Vec<String>,
}

fn extract_global_flags(argv: &[String]) -> Result<GlobalParse> {
    let mut ui = UiOptions {
        json: argv.iter().any(|a| a == "--json"),
        ..UiOptions::default()
    };
    let mut profile: Option<String> = None;
    let mut rest = Vec::with_capacity(argv.len());
    let mut passthrough = false;
    let mut i = 0;

    while i < argv.len() {
        let token = &argv[i];
        if passthrough {
            rest.push(token.clone());
            i += 1;
            continue;
        }
        match token.as_str() {
            "--" => {
                passthrough = true;
                rest.push(token.clone());
            }
            "--quiet" | "-q" => ui.quiet = true,
            "--verbose" => {
                ui.verbose = true;
                // Keep `--verbose` in `rest` when `doctor` appears so its parser stays happy.
                if argv.iter().any(|a| a == "doctor") {
                    rest.push(token.clone());
                }
            }
            "--no-interactive" | "--non-interactive" => ui.no_interactive = true,
            "--ascii" => ui.ascii = true,
            "--screen-reader" => {
                ui.screen_reader = true;
                ui.ascii = true;
            }
            "--profile" => {
                let Some(val) = argv.get(i + 1) else {
                    return Err(AidError::with_kind(
                        ErrorKind::Usage,
                        "--profile requires a profile name.",
                    ));
                };
                if val != profiles::DEFAULT_PROFILE_NAME {
                    profiles::validate_name(val)?;
                }
                profile = Some(val.clone());
                i += 1;
            }
            other if other.starts_with("--profile=") => {
                let val = &other["--profile=".len()..];
                if val.is_empty() {
                    return Err(AidError::with_kind(
                        ErrorKind::Usage,
                        "--profile requires a profile name.",
                    ));
                }
                if val != profiles::DEFAULT_PROFILE_NAME {
                    profiles::validate_name(val)?;
                }
                profile = Some(val.to_string());
            }
            _ => rest.push(token.clone()),
        }
        i += 1;
    }

    Ok(GlobalParse { ui, profile, rest })
}

struct ProfileOverrideGuard;
impl Drop for ProfileOverrideGuard {
    fn drop(&mut self) {
        profiles::set_override(None);
    }
}

/// Run every command in `argv`, stopping at the first failure.
///
/// Returns the process exit code: 0 on success, 1 on the first error.
pub fn run(argv: &[String]) -> i32 {
    let parsed = match extract_global_flags(argv) {
        Ok(parsed) => parsed,
        Err(err) => {
            terminal::configure_ui(UiOptions::default());
            terminal::failure_detailed(&err);
            return 1;
        }
    };
    terminal::configure_ui(parsed.ui);
    profiles::set_override(parsed.profile);
    let _guard = ProfileOverrideGuard;

    let clean_argv = &parsed.rest;
    let mut skip_update_notice = parsed.ui.quiet
        || clean_argv
            .iter()
            .any(|arg| matches!(arg.as_str(), "--offline" | "--json" | "--help" | "-h"));
    for chain in split_command_chain(clean_argv) {
        if let Some(first) = chain.first() {
            if matches!(
                first.as_str(),
                "doctor"
                    | "network"
                    | "migrate"
                    | "completions"
                    | "upgrade"
                    | "cache"
                    | "suggest"
                    | "search"
                    | "examples"
                    | "menu"
                    | "help"
                    | "h"
                    | "--help"
                    | "-h"
                    | "version"
                    | "-v"
                    | "--version"
            ) {
                skip_update_notice = true;
            }
        }
        if let Err(err) = run_command(&chain) {
            if !err.is_silent() {
                terminal::failure_detailed(&err);
            }
            return 1;
        }
    }
    if !skip_update_notice {
        crate::update::maybe_notify(clean_argv);
    }
    0
}

/// Split on the `;`, `;;` and `\;` chain separators used by v1.
pub fn split_command_chain(argv: &[String]) -> Vec<Vec<String>> {
    let mut chains: Vec<Vec<String>> = Vec::new();
    let mut current: Vec<String> = Vec::new();

    for token in argv {
        if token == ";" || token == ";;" || token == "\\;" {
            if !current.is_empty() {
                chains.push(strip_cli_prefix(&current));
            }
            current.clear();
            continue;
        }
        current.push(token.clone());
    }
    if !current.is_empty() {
        chains.push(strip_cli_prefix(&current));
    }
    if chains.is_empty() {
        chains.push(Vec::new());
    }
    chains
}

fn strip_cli_prefix(argv: &[String]) -> Vec<String> {
    if argv
        .first()
        .map(|token| ALIASES.contains(&token.as_str()))
        .unwrap_or(false)
    {
        argv[1..].to_vec()
    } else {
        argv.to_vec()
    }
}

/// Normalise compatibility shorthands (`init`, `app`, bare `list`, ...).
pub fn normalize(command: &str, args: &[String]) -> (&'static str, Vec<String>) {
    match command {
        "init" => ("setup", args.to_vec()),
        "app" => ("apps", args.to_vec()),
        "list" | "create" | "get" | "update" | "delete" => {
            let mut rest = Vec::new();
            let mut iter = args.iter();
            if let Some(first) = iter.next() {
                if first != "app" {
                    rest.push(first.clone());
                }
            }
            rest.extend(iter.cloned());
            let sub = match command {
                "list" => "list",
                "create" => "create",
                "get" => "get",
                "update" => "update",
                _ => "delete",
            };
            let mut argv = vec![sub.to_string()];
            argv.extend(rest);
            ("apps", argv)
        }
        "setup" => ("setup", args.to_vec()),
        "login" => ("login", args.to_vec()),
        "logout" => ("logout", args.to_vec()),
        "whoami" => ("whoami", args.to_vec()),
        "apps" => ("apps", args.to_vec()),
        "clients" => ("clients", args.to_vec()),
        "link" => ("link", args.to_vec()),
        "sync" => ("sync", args.to_vec()),
        "test-auth" => ("test-auth", args.to_vec()),
        "doctor" => ("doctor", args.to_vec()),
        "network" => ("network", args.to_vec()),
        "project" | "projects" => ("project", args.to_vec()),
        "sdk" => ("sdk", args.to_vec()),
        "config" => ("config", args.to_vec()),
        "cache" => ("cache", args.to_vec()),
        "upgrade" => ("upgrade", args.to_vec()),
        "migrate" => ("migrate", args.to_vec()),
        "completions" => ("completions", args.to_vec()),
        "menu" => ("menu", args.to_vec()),
        "search" => ("search", args.to_vec()),
        "examples" => ("examples", args.to_vec()),
        "suggest" => ("suggest", args.to_vec()),
        _ => ("", args.to_vec()),
    }
}

fn run_command(argv: &[String]) -> Result<()> {
    let Some(command) = argv.first() else {
        return commands::discover::run_dashboard();
    };

    if matches!(command.as_str(), "help" | "h" | "--help" | "-h") {
        print_help();
        return Ok(());
    }
    if matches!(command.as_str(), "version" | "-v" | "--version") {
        println!("ace-id {}", version());
        return Ok(());
    }

    let args = &argv[1..];
    let (name, args) = normalize(command, args);

    match name {
        "setup" => commands::setup::run(&args),
        "login" => commands::login::run(&args),
        "logout" => commands::logout::run(&args),
        "whoami" => commands::whoami::run(&args),
        "test-auth" => commands::test_auth::run(&args),
        "apps" => commands::apps::run(&args),
        "clients" => commands::clients::run(&args),
        "link" => commands::link::run(&args),
        "sync" => commands::sync::run(&args),
        "project" => commands::project::run(&args),
        "sdk" => commands::sdk::run(&args),
        "config" => commands::config::run(&args),
        "cache" => commands::cache::run(&args),
        "upgrade" => commands::upgrade::run(&args),
        "migrate" => commands::migrate::run(&args),
        "completions" => commands::completions::run(&args),
        "network" => commands::network::run(&args),
        "menu" => commands::discover::run_menu(&args),
        "search" => commands::discover::run_search(&args),
        "examples" => commands::discover::run_examples(&args),
        "suggest" => commands::discover::run_suggest(&args),
        "doctor" => crate::doctor::run(&args),
        _ => {
            let mut err = AidError::with_kind(
                ErrorKind::UnknownCommand,
                format!("Unknown command: {command}"),
            );
            if let Some(hint) = commands::discover::closest_command(command) {
                err = err
                    .with_suggestion(format!("Did you mean `aid {hint}`?"))
                    .with_hint(format!("aid {hint} --help"));
            }
            Err(err)
        }
    }
}

/// Render the top-level help screen (identical structure to v1).
pub fn print_help() {
    // `withScreen` in v1 clears the visible screen only on a terminal.
    terminal::clear_screen();
    terminal::show_banner(version());

    println!("  {}", terminal::dim("USAGE"));
    println!();
    println!("    aid <command> [options]");
    println!("    aid <command> [options] \\; aid <command> [options]");
    println!();
    println!("  {}", terminal::dim("COMMANDS"));
    command_list(&[
        (
            "setup",
            "Set up a project; --recover cleans interrupted setup (--force confirms)",
        ),
        ("init", "Alias for setup"),
        ("login", "Sign in via Ace ID"),
        ("logout", "Sign out"),
        ("whoami [--json]", "Show signed-in account"),
        (
            "test-auth [--json]",
            "Verify the current session; supports JSON output",
        ),
        (
            "doctor [--json] [--fix] [--dry-run] [--report]",
            "Diagnose environment, auth, network, project, and SDK health",
        ),
        (
            "network diagnose [--json]",
            "Check DNS, proxy routing, TCP, TLS, and API reachability",
        ),
        (
            "project <list|current|switch|add|remove|prune>",
            "Manage and switch between registered local projects",
        ),
        ("apps", "Manage applications"),
        (
            "link",
            "Link an application to this folder and write .aid.json",
        ),
        (
            "sync [--dry-run]",
            "Preview or apply remote metadata changes for this folder",
        ),
        (
            "sdk <status|install|pin|unpin|upgrade|repair>",
            "Inspect, pin, or manage the project's Ace ID SDK",
        ),
        (
            "config <show|validate|path|profile>",
            "Inspect, validate, locate CLI config, and manage profiles",
        ),
        ("cache <status|clean>", "Inspect or clean CLI cache files"),
        (
            "upgrade [--check] [--channel stable|next] [--rollback]",
            "Check for, install, or roll back a CLI release",
        ),
        (
            "migrate [status|apply]",
            "Inspect and migrate legacy ace-id-cli / ace-id-sdk state",
        ),
        (
            "completions <shell>",
            "Generate shell completions (bash, zsh, fish, powershell)",
        ),
        ("menu", "Open the categorized interactive command menu"),
        ("search <keyword>", "Search commands and workflow examples"),
        ("examples [topic]", "Show copy-ready workflow examples"),
        ("suggest [words...]", "Context-aware command suggestions"),
        ("clients", "Manage OAuth clients"),
        ("version", "Show CLI version"),
        ("help", "Show this message"),
    ]);
    println!();
    println!("  {}", terminal::dim("GLOBAL FLAGS"));
    command_list(&[
        ("-q, --quiet", "Suppress informational output"),
        ("--verbose", "Show extra diagnostic details"),
        ("--no-interactive", "Disable prompts and interactive menus"),
        ("--ascii", "Use ASCII-only status indicators and borders"),
        (
            "--screen-reader",
            "Plain, unstyled, screen-reader-friendly output",
        ),
        ("--profile <name>", "Run with a named configuration profile"),
    ]);
    println!();
    println!("  {}", terminal::dim("SHORT FLAGS"));
    command_list(&[
        ("-h", "Alias for --help"),
        ("-i", "Alias for --interactive / --id by command"),
        ("-n", "Alias for --name"),
        ("-r", "Alias for --redirect"),
        ("-s", "Alias for --scope"),
        ("-d", "Alias for --description"),
        ("-c", "Alias for --client"),
        ("-p", "Alias for --public"),
        ("-f", "Alias for --force"),
        ("-v", "Alias for --version"),
    ]);
    println!();
    println!("  {}", terminal::dim("APPS SUBCOMMANDS"));
    command_list(&[
        ("apps list", "List applications"),
        ("apps create --name <name>", "Create an application"),
        ("apps get <id>", "Show an application"),
        ("apps update <id> --name <name>", "Update application name"),
        ("apps delete <id>...", "Delete one or more applications"),
        ("app <subcommand>", "Compatibility alias for apps"),
        (
            "create app ...",
            "Compatibility shorthand for apps create ...",
        ),
    ]);
    println!();
    println!("  {}", terminal::dim("PROJECT LINKING"));
    command_list(&[
        (
            "link <app_id>",
            "Link an existing app to the current folder",
        ),
        (
            "link <app_id> --client <client_id>",
            "Link an app and record an OAuth client",
        ),
        ("sync [--dry-run]", "Preview or apply metadata changes"),
        ("sync <app_id>", "Replace the current link with an app"),
    ]);
    println!();
    println!("  {}", terminal::dim("CLIENTS SUBCOMMANDS"));
    command_list(&[
        (
            "clients list",
            "List clients with app ownership and link diagnostics",
        ),
        (
            "clients create --name <n> --redirect <uri>",
            "Create a client",
        ),
        ("clients get <client_id>", "Show one client"),
        ("clients delete <client_id>", "Delete a client"),
        (
            "clients rotate-secret <client_id>",
            "Rotate a client secret",
        ),
    ]);
    println!();
    println!("  {}", terminal::dim("COMMAND CHAINING"));
    command_list(&[
        (
            "aid setup -i \\; aid create app -n my-app",
            "Run full commands sequentially",
        ),
        (
            "aid login \\; aid apps list",
            "Stop immediately if a command fails",
        ),
    ]);
    println!();
    println!("  {}", terminal::dim("ALIASES"));
    command_list(&[
        ("aid", "Canonical command"),
        ("ace-id", "Compatibility alias"),
        ("aidc", "Compatibility alias"),
        ("app", "Compatibility alias for apps"),
    ]);
    println!();
    println!("  {}", terminal::dim("SUPPORT"));
    command_list(&[
        ("Docs", "https://docs.ace-base.cc"),
        ("Support", "https://bsky.app/profile/ace-base.cc"),
    ]);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| value.to_string()).collect()
    }

    #[test]
    fn chains_split_on_separators() {
        let chains = split_command_chain(&args(&["login", ";", "apps", "list"]));
        assert_eq!(chains.len(), 2);
        assert_eq!(chains[0], args(&["login"]));
        assert_eq!(chains[1], args(&["apps", "list"]));
    }

    #[test]
    fn escaped_and_double_separators_also_split() {
        let chains = split_command_chain(&args(&["a", "\\;", "b", ";;", "c"]));
        assert_eq!(chains.len(), 3);
    }

    #[test]
    fn empty_input_yields_one_empty_chain() {
        assert_eq!(split_command_chain(&[]).len(), 1);
        assert!(split_command_chain(&[])[0].is_empty());
    }

    #[test]
    fn binary_aliases_are_stripped() {
        let chains = split_command_chain(&args(&["ace-id", "login"]));
        assert_eq!(chains[0], args(&["login"]));
    }

    #[test]
    fn compatibility_shorthands_normalise() {
        assert_eq!(normalize("init", &[]).0, "setup");
        assert_eq!(normalize("app", &args(&["list"])).0, "apps");
        let (name, args_out) = normalize("list", &[]);
        assert_eq!(name, "apps");
        assert_eq!(args_out, args(&["list"]));
        let (name, args_out) = normalize("create", &args(&["app", "-n", "x"]));
        assert_eq!(name, "apps");
        assert_eq!(args_out, args(&["create", "-n", "x"]));
    }

    #[test]
    fn unknown_commands_are_reported() {
        let code = run(&args(&["definitely-not-a-command"]));
        assert_eq!(code, 1);
    }

    #[test]
    fn version_prints_the_crate_version() {
        assert_eq!(version(), env!("CARGO_PKG_VERSION"));
    }
}
