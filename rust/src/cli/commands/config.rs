//! `aid config` — inspect, validate, and locate CLI configuration without exposing secrets.

use serde_json::{json, Map, Value};

use crate::config::{paths, profiles, project_config, Config};
use crate::error::{AidError, ErrorKind, Result};
use crate::sdk::install::{SDK_INSTALL_TIMEOUT_ENV, SDK_RELEASE_BASE_ENV};
use crate::terminal::{bold, dim, info, json_output, success, table, warn};
use crate::update::{DISABLE_ENV, UPDATE_URL_ENV};
use crate::util;

const USAGE: &str = "Usage: aid config <show|validate|path|profile> [options]";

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
        "show" => run_show(rest),
        "validate" => run_validate(rest),
        "path" => run_path(rest),
        "profile" | "profiles" => run_profile(rest),
        other => Err(AidError::new(format!(
            "Unknown config subcommand: {other}\n{USAGE}"
        ))),
    }
}

fn print_help() {
    println!(
        "\
{USAGE}

SUBCOMMANDS
  show [--json]                               Show effective config, sources, and paths (redacted)
  validate [--json]                           Validate env vars, profiles.json, proxies, .aid.json
  path [--json]                               Print configuration directory and key file paths
  profile <list|create|use|delete|current|show>
                                              Manage named configuration profiles and token isolation"
    );
}

fn parse_json_flag(argv: &[String], usage: &str) -> Result<Option<bool>> {
    let mut as_json = false;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("{usage}");
                return Ok(None);
            }
            "--json" => as_json = true,
            other => return Err(AidError::new(format!("Unknown flag: {other}\n{usage}"))),
        }
    }
    Ok(Some(as_json))
}

fn env_source(key: &str) -> &'static str {
    match std::env::var(key) {
        Ok(value) if !value.trim().is_empty() => "env",
        _ => "default",
    }
}

fn redacted_env_url(key: &str) -> Option<String> {
    let raw = std::env::var(key).ok()?;
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    Some(
        util::redact_url_credentials(trimmed)
            .unwrap_or_else(|| "[REDACTED_INVALID_URL]".to_string()),
    )
}

fn resolve_paths() -> Result<(String, String, String)> {
    let dir = paths::config_dir()?;
    let tokens = paths::tokens_file()?;
    let cache = paths::update_cache_file()?;
    Ok((
        dir.display().to_string(),
        tokens.display().to_string(),
        cache.display().to_string(),
    ))
}

fn run_show(argv: &[String]) -> Result<()> {
    let Some(as_json) = parse_json_flag(argv, "Usage: aid config show [--json]")? else {
        return Ok(());
    };
    let config = Config::from_env()?;
    let (config_dir, tokens_file, update_cache) = resolve_paths()?;

    let mut values = Map::new();
    values.insert("issuer".to_string(), json!(config.issuer));
    values.insert("client_id".to_string(), json!(config.client_id));
    values.insert("callback_port".to_string(), json!(config.callback_port));
    values.insert("redirect_uri".to_string(), json!(config.redirect_uri));
    values.insert("scopes".to_string(), json!(config.scopes));
    values.insert(
        "request_timeout_ms".to_string(),
        json!(config.request_timeout.as_millis() as u64),
    );
    values.insert(
        "callback_timeout_ms".to_string(),
        json!(config.callback_timeout.as_millis() as u64),
    );
    values.insert(
        "refresh_leeway_ms".to_string(),
        json!(config.refresh_leeway_ms),
    );
    values.insert(
        "update_check_disabled".to_string(),
        json!(std::env::var_os(DISABLE_ENV).is_some()),
    );
    if let Some(proxy) = redacted_env_url("HTTPS_PROXY").or_else(|| redacted_env_url("https_proxy"))
    {
        values.insert("https_proxy".to_string(), json!(proxy));
    }
    if let Some(proxy) = redacted_env_url("HTTP_PROXY").or_else(|| redacted_env_url("http_proxy")) {
        values.insert("http_proxy".to_string(), json!(proxy));
    }
    if let Some(no_proxy) = std::env::var("NO_PROXY")
        .ok()
        .filter(|v| !v.trim().is_empty())
        .or_else(|| {
            std::env::var("no_proxy")
                .ok()
                .filter(|v| !v.trim().is_empty())
        })
    {
        values.insert("no_proxy".to_string(), json!(no_proxy));
    }

    let sources = json!({
        "issuer": env_source("AIDC_ISSUER"),
        "client_id": env_source("AIDC_CLIENT_ID"),
        "callback_port": env_source("AIDC_PORT"),
        "scopes": env_source("AIDC_SCOPES"),
        "request_timeout_ms": env_source("AIDC_REQUEST_TIMEOUT_MS"),
        "callback_timeout_ms": env_source("AIDC_CALLBACK_TIMEOUT_MS"),
        "refresh_leeway_ms": env_source("AIDC_REFRESH_LEEWAY_MS"),
        "update_check_disabled": if std::env::var_os(DISABLE_ENV).is_some() { "env" } else { "default" },
    });
    let paths_obj = json!({
        "config_dir": config_dir,
        "tokens_file": tokens_file,
        "update_cache": update_cache,
    });

    let active_profile = paths::config_dir()
        .ok()
        .and_then(|dir| profiles::active_name_best_effort(&dir))
        .unwrap_or_else(|| profiles::DEFAULT_PROFILE_NAME.to_string());

    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "profile": active_profile,
            "values": values,
            "sources": sources,
            "paths": paths_obj,
        }));
        return Ok(());
    }

    println!("{}", bold("Ace ID CLI Configuration"));
    println!("  {:<22} {}", dim("profile:"), active_profile);
    for (key, value) in &values {
        let src = sources.get(key).and_then(Value::as_str).unwrap_or("env");
        let rendered = match value {
            Value::String(s) => s.clone(),
            other => other.to_string(),
        };
        println!(
            "  {:<22} {} {}",
            dim(&format!("{key}:")),
            rendered,
            dim(&format!("({src})"))
        );
    }
    println!();
    println!(
        "  {:<22} {}",
        dim("config_dir:"),
        paths_obj["config_dir"].as_str().unwrap_or("")
    );
    println!(
        "  {:<22} {}",
        dim("tokens_file:"),
        paths_obj["tokens_file"].as_str().unwrap_or("")
    );
    println!(
        "  {:<22} {}",
        dim("update_cache:"),
        paths_obj["update_cache"].as_str().unwrap_or("")
    );
    Ok(())
}

fn run_validate(argv: &[String]) -> Result<()> {
    let Some(as_json) = parse_json_flag(argv, "Usage: aid config validate [--json]")? else {
        return Ok(());
    };
    let mut errors: Vec<Value> = Vec::new();
    let mut warnings: Vec<Value> = Vec::new();

    // Validate each core variable independently so all problems are reported at once.
    type EnvValidator = (&'static str, fn(&str) -> bool, &'static str);
    let checks: [EnvValidator; 5] = [
        (
            "AIDC_ISSUER",
            |v| Config::from_lookup(|k| (k == "AIDC_ISSUER").then(|| v.to_string())).is_ok(),
            "AIDC_ISSUER must be a valid HTTPS URL (or loopback HTTP) without credentials, query, or fragment.",
        ),
        (
            "AIDC_PORT",
            |v| Config::from_lookup(|k| (k == "AIDC_PORT").then(|| v.to_string())).is_ok(),
            "AIDC_PORT must be an integer between 1 and 65535.",
        ),
        (
            "AIDC_REQUEST_TIMEOUT_MS",
            |v| Config::from_lookup(|k| (k == "AIDC_REQUEST_TIMEOUT_MS").then(|| v.to_string())).is_ok(),
            "AIDC_REQUEST_TIMEOUT_MS must be a positive integer.",
        ),
        (
            "AIDC_CALLBACK_TIMEOUT_MS",
            |v| Config::from_lookup(|k| (k == "AIDC_CALLBACK_TIMEOUT_MS").then(|| v.to_string())).is_ok(),
            "AIDC_CALLBACK_TIMEOUT_MS must be a positive integer.",
        ),
        (
            "AIDC_REFRESH_LEEWAY_MS",
            |v| Config::from_lookup(|k| (k == "AIDC_REFRESH_LEEWAY_MS").then(|| v.to_string())).is_ok(),
            "AIDC_REFRESH_LEEWAY_MS must be a positive integer.",
        ),
    ];

    for (key, predicate, message) in checks {
        if let Ok(value) = std::env::var(key) {
            if !value.is_empty() && !predicate(&value) {
                errors.push(json!({ "key": key, "message": message }));
            }
        }
    }

    if let Ok(raw) = std::env::var(SDK_INSTALL_TIMEOUT_ENV) {
        if !raw.trim().is_empty() && !raw.trim().parse::<u64>().is_ok_and(|value| value > 0) {
            errors.push(json!({
                "key": SDK_INSTALL_TIMEOUT_ENV,
                "message": "AIDC_SDK_INSTALL_TIMEOUT_MS must be a positive integer."
            }));
        }
    }

    for url_key in [SDK_RELEASE_BASE_ENV, UPDATE_URL_ENV] {
        if let Ok(raw) = std::env::var(url_key) {
            let trimmed = raw.trim();
            if !trimmed.is_empty() && !crate::http::is_permitted_download_url(trimmed) {
                errors.push(json!({
                    "key": url_key,
                    "message": format!("{url_key} must be an HTTPS or 127.0.0.1 HTTP URL without credentials.")
                }));
            }
        }
    }

    for proxy_key in [
        "HTTPS_PROXY",
        "https_proxy",
        "HTTP_PROXY",
        "http_proxy",
        "ALL_PROXY",
        "all_proxy",
    ] {
        if let Ok(raw) = std::env::var(proxy_key) {
            let trimmed = raw.trim();
            if !trimmed.is_empty() {
                match url::Url::parse(trimmed) {
                    Ok(url) if matches!(url.scheme(), "http" | "https" | "socks5" | "socks5h") => {}
                    Ok(_) => errors.push(json!({
                        "key": proxy_key,
                        "message": format!("{proxy_key} uses an unsupported proxy scheme.")
                    })),
                    Err(_) => errors.push(json!({
                        "key": proxy_key,
                        "message": format!("{proxy_key} is not a valid URL.")
                    })),
                }
            }
        }
    }

    match paths::config_dir() {
        Err(err) => errors.push(json!({ "key": "config_dir", "message": err.message() })),
        Ok(dir) => {
            if let Err(err) = profiles::load_from(&dir) {
                errors.push(json!({ "key": profiles::PROFILES_FILE, "message": err.message() }));
            }
        }
    }

    if let Ok(cwd) = std::env::current_dir() {
        let project_file = cwd.join(project_config::CONFIG_FILE);
        match project_config::read(&project_file, project_config::CONFIG_FILE) {
            Ok(Some(map)) => {
                if !map
                    .get("app_id")
                    .and_then(Value::as_str)
                    .is_some_and(|s| !s.trim().is_empty())
                {
                    warnings.push(json!({
                        "key": ".aid.json",
                        "message": ".aid.json is missing a valid app_id."
                    }));
                }
            }
            Ok(None) => {}
            Err(err) => {
                errors.push(json!({ "key": ".aid.json", "message": err.message() }));
            }
        }
    }

    let valid = errors.is_empty();
    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "valid": valid,
            "errors": errors,
            "warnings": warnings,
        }));
    } else if valid {
        success("Configuration is valid.");
        for item in &warnings {
            warn(&format!(
                "{}: {}",
                item["key"].as_str().unwrap_or(""),
                item["message"].as_str().unwrap_or("")
            ));
        }
    } else {
        for item in &errors {
            crate::terminal::failure(&format!(
                "{}: {}",
                item["key"].as_str().unwrap_or(""),
                item["message"].as_str().unwrap_or("")
            ));
        }
        for item in &warnings {
            warn(&format!(
                "{}: {}",
                item["key"].as_str().unwrap_or(""),
                item["message"].as_str().unwrap_or("")
            ));
        }
    }

    if valid {
        Ok(())
    } else {
        Err(AidError::silent())
    }
}

fn run_path(argv: &[String]) -> Result<()> {
    let Some(as_json) = parse_json_flag(argv, "Usage: aid config path [--json]")? else {
        return Ok(());
    };
    let (config_dir, tokens_file, update_cache) = resolve_paths()?;
    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "config_dir": config_dir,
            "tokens_file": tokens_file,
            "update_cache": update_cache,
        }));
        return Ok(());
    }
    println!("{config_dir}");
    Ok(())
}

fn run_profile(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid config profile <list|create|use|delete|current|show> [options]";
    let Some(sub) = argv.first().map(String::as_str) else {
        println!("{usage}");
        return Err(AidError::with_kind(ErrorKind::Usage, usage));
    };
    if matches!(sub, "--help" | "-h" | "help") {
        println!(
            "\
{usage}

SUBCOMMANDS
  list [--json]                   List saved profiles and highlight the active one
  current [--json]                Print the active profile name (default if unset)
  show [<name>] [--json]          Show settings and isolated token path for a profile
  create <name> [--issuer <url>] [--client-id <id>] [--port <n>] [--scopes <s>] [--use] [--json]
                                  Create or update a named profile
  use <name|default> [--json]     Switch the active profile (use `default` to reset)
  delete <name> [--purge-tokens] [--json]
                                  Delete a named profile (optionally delete its token file)"
        );
        return Ok(());
    }
    let rest = &argv[1..];
    match sub {
        "list" | "ls" => profile_list(rest),
        "current" => profile_current(rest),
        "show" => profile_show(rest),
        "create" | "set" => profile_create(rest),
        "use" | "switch" => profile_use(rest),
        "delete" | "rm" => profile_delete(rest),
        other => Err(AidError::with_kind(
            ErrorKind::Usage,
            format!("Unknown profile subcommand: {other}\n{usage}"),
        )),
    }
}

fn profile_list(argv: &[String]) -> Result<()> {
    let Some(as_json) = parse_json_flag(argv, "Usage: aid config profile list [--json]")? else {
        return Ok(());
    };
    let dir = paths::config_dir()?;
    let store = profiles::load_from(&dir)?;
    let active = profiles::active_name_best_effort(&dir)
        .unwrap_or_else(|| profiles::DEFAULT_PROFILE_NAME.to_string());

    let mut items = vec![json!({
        "name": profiles::DEFAULT_PROFILE_NAME,
        "active": active == profiles::DEFAULT_PROFILE_NAME,
        "issuer": null,
        "tokens_file": profiles::tokens_file_for(&dir, None).display().to_string(),
    })];
    let mut rows = vec![vec![
        if active == profiles::DEFAULT_PROFILE_NAME {
            "* default".to_string()
        } else {
            "default".to_string()
        },
        "(default / env)".to_string(),
        profiles::tokens_file_for(&dir, None).display().to_string(),
    ]];
    for (name, settings) in &store.profiles {
        let is_active = active == *name;
        let tokens_path = profiles::tokens_file_for(&dir, Some(name))
            .display()
            .to_string();
        items.push(json!({
            "name": name,
            "active": is_active,
            "issuer": settings.issuer,
            "client_id": settings.client_id,
            "callback_port": settings.callback_port,
            "tokens_file": tokens_path,
        }));
        rows.push(vec![
            if is_active {
                format!("* {name}")
            } else {
                name.clone()
            },
            settings
                .issuer
                .clone()
                .unwrap_or_else(|| "(inherit default)".to_string()),
            tokens_path,
        ]);
    }
    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "active": active,
            "profiles": items,
        }));
        return Ok(());
    }
    table(&["PROFILE", "ISSUER", "TOKENS FILE"], &rows);
    Ok(())
}

fn profile_current(argv: &[String]) -> Result<()> {
    let Some(as_json) = parse_json_flag(argv, "Usage: aid config profile current [--json]")? else {
        return Ok(());
    };
    let dir = paths::config_dir()?;
    let active = profiles::active_name_best_effort(&dir)
        .unwrap_or_else(|| profiles::DEFAULT_PROFILE_NAME.to_string());
    let tokens_file = profiles::tokens_file_for(
        &dir,
        (active != profiles::DEFAULT_PROFILE_NAME).then_some(active.as_str()),
    );
    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "profile": active,
            "tokens_file": tokens_file.display().to_string(),
        }));
    } else {
        println!("{active}");
    }
    Ok(())
}

fn profile_show(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid config profile show [<name>] [--json]";
    let mut name: Option<String> = None;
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
            other if name.is_none() => name = Some(other.to_string()),
            other => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unexpected argument: {other}\n{usage}"),
                ));
            }
        }
    }
    let dir = paths::config_dir()?;
    let store = profiles::load_from(&dir)?;
    let target = name
        .or_else(|| profiles::active_name_best_effort(&dir))
        .unwrap_or_else(|| profiles::DEFAULT_PROFILE_NAME.to_string());
    let settings = if target == profiles::DEFAULT_PROFILE_NAME {
        profiles::ProfileSettings::default()
    } else {
        store.profiles.get(&target).cloned().ok_or_else(|| {
            AidError::with_kind(
                ErrorKind::NotFound,
                format!("Profile `{target}` does not exist."),
            )
        })?
    };
    let tokens_file = profiles::tokens_file_for(
        &dir,
        (target != profiles::DEFAULT_PROFILE_NAME).then_some(target.as_str()),
    );
    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "name": target,
            "settings": settings,
            "tokens_file": tokens_file.display().to_string(),
        }));
    } else {
        println!("  {:<18} {}", dim("Profile:"), bold(&target));
        if let Some(issuer) = &settings.issuer {
            println!("  {:<18} {issuer}", dim("Issuer:"));
        }
        if let Some(cid) = &settings.client_id {
            println!("  {:<18} {cid}", dim("Client ID:"));
        }
        if let Some(port) = settings.callback_port {
            println!("  {:<18} {port}", dim("Callback port:"));
        }
        if let Some(scopes) = &settings.scopes {
            println!("  {:<18} {scopes}", dim("Scopes:"));
        }
        println!("  {:<18} {}", dim("Tokens file:"), tokens_file.display());
    }
    Ok(())
}

fn profile_create(argv: &[String]) -> Result<()> {
    let usage =
        "Usage: aid config profile create <name> [--issuer <url>] [--client-id <id>] [--port <n>] [--scopes <s>] [--use] [--json]";
    let mut name: Option<String> = None;
    let mut settings = profiles::ProfileSettings::default();
    let mut activate = false;
    let mut as_json = false;
    let mut i = 0;
    while i < argv.len() {
        match argv[i].as_str() {
            "--help" | "-h" => {
                println!("{usage}");
                return Ok(());
            }
            "--use" => activate = true,
            "--json" => as_json = true,
            "--issuer" => {
                let Some(val) = argv.get(i + 1) else {
                    return Err(AidError::with_kind(
                        ErrorKind::Usage,
                        "--issuer requires a value.",
                    ));
                };
                settings.issuer = Some(crate::config::normalize_issuer(val)?);
                i += 1;
            }
            "--client-id" => {
                let Some(val) = argv.get(i + 1) else {
                    return Err(AidError::with_kind(
                        ErrorKind::Usage,
                        "--client-id requires a value.",
                    ));
                };
                if val.trim().is_empty() {
                    return Err(AidError::with_kind(
                        ErrorKind::ConfigInvalid,
                        "--client-id must not be empty.",
                    ));
                }
                settings.client_id = Some(val.trim().to_string());
                i += 1;
            }
            "--port" => {
                let Some(val) = argv.get(i + 1) else {
                    return Err(AidError::with_kind(
                        ErrorKind::Usage,
                        "--port requires a value.",
                    ));
                };
                settings.callback_port = Some(crate::config::parse_port(Some(val.as_str()))?);
                i += 1;
            }
            "--scopes" => {
                let Some(val) = argv.get(i + 1) else {
                    return Err(AidError::with_kind(
                        ErrorKind::Usage,
                        "--scopes requires a value.",
                    ));
                };
                settings.scopes = Some(val.trim().to_string());
                i += 1;
            }
            other if other.starts_with('-') => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unknown flag: {other}\n{usage}"),
                ));
            }
            other if name.is_none() => name = Some(other.to_string()),
            other => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unexpected argument: {other}\n{usage}"),
                ));
            }
        }
        i += 1;
    }
    let Some(name) = name else {
        return Err(AidError::with_kind(ErrorKind::Usage, usage));
    };
    profiles::validate_name(&name)?;
    let dir = paths::config_dir()?;
    let mut store = profiles::load_from(&dir)?;
    store.profiles.insert(name.clone(), settings.clone());
    if activate {
        store.active = Some(name.clone());
    }
    profiles::save_to(&dir, &store)?;
    let tokens_file = profiles::tokens_file_for(&dir, Some(&name));
    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "name": name,
            "active": store.active.as_deref() == Some(name.as_str()),
            "settings": settings,
            "tokens_file": tokens_file.display().to_string(),
        }));
    } else {
        success(&format!(
            "Saved profile `{name}` (tokens isolated at {}).",
            tokens_file.display()
        ));
        if activate {
            info(&format!("Switched active profile to `{name}`."));
        }
    }
    Ok(())
}

fn profile_use(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid config profile use <name|default> [--json]";
    let mut name: Option<String> = None;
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
            other if name.is_none() => name = Some(other.to_string()),
            other => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unexpected argument: {other}\n{usage}"),
                ));
            }
        }
    }
    let Some(name) = name else {
        return Err(AidError::with_kind(ErrorKind::Usage, usage));
    };
    let dir = paths::config_dir()?;
    let mut store = profiles::load_from(&dir)?;
    let target = if name == profiles::DEFAULT_PROFILE_NAME {
        store.active = None;
        None
    } else {
        profiles::validate_name(&name)?;
        if !store.profiles.contains_key(&name) {
            return Err(AidError::with_kind(
                ErrorKind::NotFound,
                format!(
                    "Profile `{name}` does not exist. Create it with `aid config profile create {name}`."
                ),
            ));
        }
        store.active = Some(name.clone());
        Some(name.as_str())
    };
    profiles::save_to(&dir, &store)?;
    let tokens_file = profiles::tokens_file_for(&dir, target);
    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "active": target.unwrap_or(profiles::DEFAULT_PROFILE_NAME),
            "tokens_file": tokens_file.display().to_string(),
        }));
    } else {
        success(&format!(
            "Active profile set to `{}` (tokens: {}).",
            target.unwrap_or(profiles::DEFAULT_PROFILE_NAME),
            tokens_file.display()
        ));
    }
    Ok(())
}

fn profile_delete(argv: &[String]) -> Result<()> {
    let usage = "Usage: aid config profile delete <name> [--purge-tokens] [--json]";
    let mut name: Option<String> = None;
    let mut purge = false;
    let mut as_json = false;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("{usage}");
                return Ok(());
            }
            "--purge-tokens" => purge = true,
            "--json" => as_json = true,
            other if other.starts_with('-') => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unknown flag: {other}\n{usage}"),
                ));
            }
            other if name.is_none() => name = Some(other.to_string()),
            other => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unexpected argument: {other}\n{usage}"),
                ));
            }
        }
    }
    let Some(name) = name else {
        return Err(AidError::with_kind(ErrorKind::Usage, usage));
    };
    if name == profiles::DEFAULT_PROFILE_NAME {
        return Err(AidError::with_kind(
            ErrorKind::ConfigInvalid,
            "The built-in `default` profile cannot be deleted.",
        ));
    }
    profiles::validate_name(&name)?;
    let dir = paths::config_dir()?;
    let mut store = profiles::load_from(&dir)?;
    if store.profiles.remove(&name).is_none() {
        return Err(AidError::with_kind(
            ErrorKind::NotFound,
            format!("Profile `{name}` does not exist."),
        ));
    }
    if store.active.as_deref() == Some(name.as_str()) {
        store.active = None;
    }
    profiles::save_to(&dir, &store)?;
    let mut tokens_removed = false;
    if purge {
        let profile_dir = dir.join("profiles").join(&name);
        if std::fs::symlink_metadata(&profile_dir).is_ok_and(|m| m.file_type().is_dir()) {
            let _ = std::fs::remove_dir_all(&profile_dir);
            tokens_removed = true;
        }
    }
    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "deleted": name,
            "tokens_removed": tokens_removed,
        }));
    } else {
        success(&format!("Deleted profile `{name}`."));
    }
    Ok(())
}
