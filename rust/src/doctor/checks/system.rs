//! Environment, installation, configuration and filesystem checks.

use std::fs;
use std::io::IsTerminal;
use std::net::TcpListener;

use serde_json::{Map, Value};

use crate::config::project_config::CONFIG_FILE;
use crate::doctor::{repair, Category, CheckResult, DoctorContext};
use crate::http::is_permitted_download_url;
use crate::sdk::install::{SDK_INSTALL_TIMEOUT_ENV, SDK_RELEASE_BASE_ENV};
use crate::update::UPDATE_URL_ENV;
use crate::util;

pub fn check_environment(ctx: &DoctorContext) -> Vec<CheckResult> {
    let mut results = Vec::new();

    let os = std::env::consts::OS;
    let arch = std::env::consts::ARCH;
    let target = util::current_target_triple().unwrap_or("custom");
    let stdout_tty = std::io::stdout().is_terminal();
    let stderr_tty = std::io::stderr().is_terminal();
    let stdin_tty = std::io::stdin().is_terminal();
    let ci = ctx.env("CI").is_some();
    let no_color = ctx.env("NO_COLOR").is_some();
    let term = ctx.env("TERM").unwrap_or("(unset)");

    results.push(
        CheckResult::pass(
            "environment.platform",
            Category::Environment,
            "Platform & terminal",
            format!("{os}/{arch} ({target})"),
        )
        .with_evidence("os", os)
        .with_evidence("arch", arch)
        .with_evidence("target", target)
        .with_evidence("stdin_tty", stdin_tty)
        .with_evidence("stdout_tty", stdout_tty)
        .with_evidence("stderr_tty", stderr_tty)
        .with_evidence("ci", ci)
        .with_evidence("no_color", no_color)
        .with_evidence("term", term),
    );

    results.push(check_browser(ctx));
    results.push(check_env_vars(ctx));
    results
}

fn check_browser(ctx: &DoctorContext) -> CheckResult {
    if let Some(browser) = ctx.env("BROWSER").map(str::trim).filter(|v| !v.is_empty()) {
        if util::command_exists(browser) {
            return CheckResult::pass(
                "environment.browser",
                Category::Environment,
                "Browser launcher",
                format!("Configured via BROWSER ({browser})."),
            )
            .with_evidence("source", "BROWSER")
            .with_evidence("command", browser);
        }
        return CheckResult::warning(
            "environment.browser",
            Category::Environment,
            "Browser launcher",
            format!("BROWSER is set to `{browser}`, which was not found on PATH."),
        )
        .with_evidence("source", "BROWSER")
        .with_remediation(
            "Update or unset BROWSER, or open the authorize URL manually during `aid login`.",
        );
    }

    let candidates: &[&str] = if cfg!(target_os = "macos") {
        &["open"]
    } else if cfg!(windows) {
        &["explorer.exe"]
    } else {
        &["termux-open-url", "xdg-open"]
    };

    for candidate in candidates {
        if util::command_exists(candidate) {
            return CheckResult::pass(
                "environment.browser",
                Category::Environment,
                "Browser launcher",
                format!("Detected `{candidate}`."),
            )
            .with_evidence("source", "default")
            .with_evidence("command", *candidate);
        }
    }

    CheckResult::warning(
        "environment.browser",
        Category::Environment,
        "Browser launcher",
        "No browser launcher found (headless environment).",
    )
    .with_remediation("Set BROWSER or copy the authorize URL printed by `aid login`.")
}

fn check_env_vars(ctx: &DoctorContext) -> CheckResult {
    let mut aidc_vars = Map::new();
    for (key, value) in &ctx.env_snapshot {
        let is_aidc = key.starts_with("AIDC_");
        let is_proxy = matches!(
            key.as_str(),
            "HTTPS_PROXY" | "https_proxy" | "HTTP_PROXY" | "http_proxy" | "NO_PROXY" | "no_proxy"
        );
        if !is_aidc && !is_proxy {
            continue;
        }
        let upper = key.to_ascii_uppercase();
        let display = if value.is_empty() {
            "(empty)".to_string()
        } else if upper.contains("SECRET")
            || upper.contains("TOKEN")
            || upper.contains("KEY")
            || upper.contains("PASS")
        {
            "[REDACTED]".to_string()
        } else if (upper.ends_with("_PROXY") && upper != "NO_PROXY")
            || value.starts_with("http://")
            || value.starts_with("https://")
        {
            util::redact_url_credentials(value).unwrap_or_else(|| "[INVALID URL]".to_string())
        } else {
            value.clone()
        };
        aidc_vars.insert(key.clone(), Value::String(display));
    }

    let count = aidc_vars.len();
    let msg = if count == 0 {
        "No AIDC_* or proxy environment overrides are set.".to_string()
    } else {
        format!("{count} AIDC_*/proxy environment variable(s) present (values redacted where sensitive).")
    };
    let mut check = CheckResult::pass(
        "environment.env_vars",
        Category::Environment,
        "Environment variables",
        msg,
    );
    check
        .evidence
        .insert("count".to_string(), Value::from(count));
    if !aidc_vars.is_empty() {
        check
            .evidence
            .insert("variables".to_string(), Value::Object(aidc_vars));
    }
    check
}

pub fn check_installation(_ctx: &DoctorContext) -> Vec<CheckResult> {
    let mut results = Vec::new();
    let version = crate::cli::version();
    let exe = std::env::current_exe().ok();
    let source = util::detect_install_source(exe.as_deref());

    let mut binary_check = match &exe {
        Some(path) => CheckResult::pass(
            "installation.binary",
            Category::Installation,
            "CLI binary",
            format!("aid {version} ({source}) at {}", path.display()),
        )
        .with_evidence("path", path.display().to_string()),
        None => CheckResult::warning(
            "installation.binary",
            Category::Installation,
            "CLI binary",
            format!("aid {version} (could not resolve executable path)."),
        ),
    };
    binary_check = binary_check
        .with_evidence("version", version)
        .with_evidence("install_source", source);
    if let Some(triple) = util::current_target_triple() {
        binary_check = binary_check.with_evidence("target", triple);
    }
    results.push(binary_check);

    let on_path = util::find_commands("aid");
    let path_check = if on_path.is_empty() {
        CheckResult::warning(
            "installation.path",
            Category::Installation,
            "PATH discovery",
            "`aid` was not found on PATH.",
        )
        .with_remediation("Add the directory containing `aid` to your PATH.")
    } else if on_path.len() > 1 {
        let joined = on_path
            .iter()
            .map(|p| p.display().to_string())
            .collect::<Vec<_>>()
            .join(", ");
        CheckResult::warning(
            "installation.path",
            Category::Installation,
            "PATH discovery",
            format!(
                "Multiple `aid` executables found on PATH ({}).",
                on_path.len()
            ),
        )
        .with_evidence("matches", joined)
        .with_remediation(
            "Remove older copies (such as legacy `ace-id-cli`) to avoid version shadowing.",
        )
    } else {
        CheckResult::pass(
            "installation.path",
            Category::Installation,
            "PATH discovery",
            format!("Resolved on PATH: {}", on_path[0].display()),
        )
        .with_evidence("path", on_path[0].display().to_string())
    };
    results.push(path_check);

    let legacy_bins = util::find_commands("ace-id-cli");
    if !legacy_bins.is_empty() {
        let joined = legacy_bins
            .iter()
            .map(|p| p.display().to_string())
            .collect::<Vec<_>>()
            .join(", ");
        results.push(
            CheckResult::warning(
                "installation.legacy_cli",
                Category::Installation,
                "Legacy CLI package",
                format!("Found legacy `ace-id-cli` binary on PATH ({joined})."),
            )
            .with_evidence("matches", joined)
            .with_remediation("Run `aid migrate` and uninstall the legacy `ace-id-cli` package."),
        );
    }

    results
}

pub fn check_configuration(ctx: &DoctorContext) -> Vec<CheckResult> {
    let mut results = Vec::new();

    match &ctx.config {
        Ok(config) => {
            results.push(
                CheckResult::pass(
                    "configuration.runtime",
                    Category::Configuration,
                    "Runtime configuration",
                    format!("Issuer {} (client {}).", config.issuer, config.client_id),
                )
                .with_evidence("issuer", config.issuer.clone())
                .with_evidence("client_id", config.client_id.clone())
                .with_evidence("callback_port", config.callback_port)
                .with_evidence("scopes", config.scopes.clone())
                .with_evidence(
                    "request_timeout_ms",
                    config.request_timeout.as_millis() as u64,
                )
                .with_evidence(
                    "callback_timeout_ms",
                    config.callback_timeout.as_millis() as u64,
                )
                .with_evidence("refresh_leeway_ms", config.refresh_leeway_ms),
            );

            // Non-destructive loopback port check.
            let port_check = match TcpListener::bind(("127.0.0.1", config.callback_port)) {
                Ok(_listener) => CheckResult::pass(
                    "configuration.callback_port",
                    Category::Configuration,
                    "OAuth callback port",
                    format!("127.0.0.1:{} is available.", config.callback_port),
                )
                .with_evidence("port", config.callback_port),
                Err(err) if err.kind() == std::io::ErrorKind::AddrInUse => CheckResult::warning(
                    "configuration.callback_port",
                    Category::Configuration,
                    "OAuth callback port",
                    format!("127.0.0.1:{} is currently in use.", config.callback_port),
                )
                .with_evidence("port", config.callback_port)
                .with_remediation("Close the process listening on that port or set AIDC_PORT before running `aid login`."),
                Err(err) => CheckResult::warning(
                    "configuration.callback_port",
                    Category::Configuration,
                    "OAuth callback port",
                    format!("Could not probe 127.0.0.1:{}: {err}", config.callback_port),
                )
                .with_evidence("port", config.callback_port),
            };
            results.push(port_check);
        }
        Err(message) => {
            results.push(
                CheckResult::fail(
                    "configuration.runtime",
                    Category::Configuration,
                    "Runtime configuration",
                    message.clone(),
                )
                .with_remediation("Fix or unset the invalid AIDC_* environment variable."),
            );
            results.push(CheckResult::skipped(
                "configuration.callback_port",
                Category::Configuration,
                "OAuth callback port",
                "Skipped because runtime configuration is invalid.",
            ));
        }
    }

    results.push(check_overrides(ctx));
    results.push(check_proxy(ctx));
    results
}

fn check_overrides(ctx: &DoctorContext) -> CheckResult {
    let mut issues = Vec::new();
    let mut evidence = Map::new();

    for key in [SDK_RELEASE_BASE_ENV, UPDATE_URL_ENV] {
        if let Some(raw) = ctx.env(key).map(str::trim).filter(|v| !v.is_empty()) {
            let redacted =
                util::redact_url_credentials(raw).unwrap_or_else(|| "[INVALID URL]".to_string());
            evidence.insert(key.to_string(), Value::String(redacted));
            if !is_permitted_download_url(raw) {
                issues.push(format!(
                    "{key} is not a permitted HTTPS or http://127.0.0.1 URL (credentials forbidden) and will be ignored."
                ));
            }
        }
    }

    if let Some(raw) = ctx
        .env(SDK_INSTALL_TIMEOUT_ENV)
        .map(str::trim)
        .filter(|v| !v.is_empty())
    {
        evidence.insert(
            SDK_INSTALL_TIMEOUT_ENV.to_string(),
            Value::String(raw.to_string()),
        );
        if !raw.parse::<u64>().is_ok_and(|ms| ms > 0) {
            issues.push(format!(
                "{SDK_INSTALL_TIMEOUT_ENV} must be a positive integer (milliseconds); default 300000ms will be used."
            ));
        }
    }

    let mut check = if issues.is_empty() {
        CheckResult::pass(
            "configuration.overrides",
            Category::Configuration,
            "Optional URL & timeout overrides",
            if evidence.is_empty() {
                "Using default endpoints and SDK install timeout.".to_string()
            } else {
                "All optional overrides are valid.".to_string()
            },
        )
    } else {
        CheckResult::warning(
            "configuration.overrides",
            Category::Configuration,
            "Optional URL & timeout overrides",
            issues.join(" "),
        )
        .with_remediation("Update or unset the reported environment variables.")
    };
    check.evidence = evidence;
    check
}

fn check_proxy(ctx: &DoctorContext) -> CheckResult {
    let mut evidence = Map::new();
    let mut invalid = Vec::new();

    for key in ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy"] {
        if let Some(raw) = ctx.env(key).map(str::trim).filter(|v| !v.is_empty()) {
            match util::redact_url_credentials(raw) {
                Some(redacted) if ureq::Proxy::new(raw).is_ok() => {
                    evidence.insert(key.to_string(), Value::String(redacted));
                }
                _ => {
                    evidence.insert(key.to_string(), Value::String("[INVALID URL]".to_string()));
                    invalid.push(key);
                }
            }
        }
    }

    for key in ["NO_PROXY", "no_proxy"] {
        if let Some(raw) = ctx.env(key) {
            evidence.insert(
                key.to_string(),
                Value::String(if raw.is_empty() {
                    "(empty)".to_string()
                } else {
                    raw.to_string()
                }),
            );
        }
    }

    let mut check = if !invalid.is_empty() {
        CheckResult::fail(
            "configuration.proxy",
            Category::Configuration,
            "HTTP proxy settings",
            format!("Invalid proxy URL in: {}.", invalid.join(", ")),
        )
        .with_remediation(
            "Set a valid proxy URL (e.g. http://proxy.example:8080) or unset the variable.",
        )
    } else if evidence.is_empty() {
        CheckResult::pass(
            "configuration.proxy",
            Category::Configuration,
            "HTTP proxy settings",
            "No proxy configured (direct connections).",
        )
    } else {
        CheckResult::pass(
            "configuration.proxy",
            Category::Configuration,
            "HTTP proxy settings",
            "Proxy configuration parsed cleanly.",
        )
    };
    check.evidence = evidence;
    check
}

pub fn check_filesystem(ctx: &DoctorContext) -> Vec<CheckResult> {
    let mut results = Vec::new();

    match &ctx.config_dir {
        Ok(dir) => {
            results.push(check_config_dir(dir));
            results.push(check_temp_files(dir));
        }
        Err(message) => {
            results.push(
                CheckResult::fail(
                    "filesystem.config_dir",
                    Category::Filesystem,
                    "Configuration directory",
                    message.clone(),
                )
                .with_remediation("Set XDG_CONFIG_HOME (or HOME / APPDATA on Windows)."),
            );
            results.push(CheckResult::skipped(
                "filesystem.temp_files",
                Category::Filesystem,
                "Temporary files",
                "Skipped because configuration directory is unavailable.",
            ));
        }
    }

    results.push(check_project_config_perms(&ctx.cwd.join(CONFIG_FILE)));

    let tmp = std::env::temp_dir();
    let tmp_check = if tmp.is_dir() {
        CheckResult::pass(
            "filesystem.temp_dir",
            Category::Filesystem,
            "System temporary directory",
            format!("Accessible at {}.", tmp.display()),
        )
        .with_evidence("path", tmp.display().to_string())
    } else {
        CheckResult::warning(
            "filesystem.temp_dir",
            Category::Filesystem,
            "System temporary directory",
            format!("Temporary directory {} is not available.", tmp.display()),
        )
    };
    results.push(tmp_check);

    results
}

fn check_config_dir(dir: &std::path::Path) -> CheckResult {
    match fs::symlink_metadata(dir) {
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => CheckResult::pass(
            "filesystem.config_dir",
            Category::Filesystem,
            "Configuration directory",
            format!(
                "{} does not exist yet (will be created on sign-in).",
                dir.display()
            ),
        )
        .with_evidence("path", dir.display().to_string())
        .with_evidence("exists", false),
        Err(err) => CheckResult::fail(
            "filesystem.config_dir",
            Category::Filesystem,
            "Configuration directory",
            format!("Could not inspect {}: {err}", dir.display()),
        ),
        Ok(meta) if meta.file_type().is_symlink() || !meta.file_type().is_dir() => {
            CheckResult::fail(
                "filesystem.config_dir",
                Category::Filesystem,
                "Configuration directory",
                format!("{} is a symlink or not a directory.", dir.display()),
            )
            .with_evidence("path", dir.display().to_string())
            .with_remediation("Replace it with a private directory owned by your user (mode 0700).")
        }
        Ok(meta) => {
            #[cfg(unix)]
            {
                let mode = super::unix_mode(&meta);
                if mode & 0o077 != 0 {
                    return CheckResult::warning(
                        "filesystem.config_dir",
                        Category::Filesystem,
                        "Configuration directory",
                        format!("{} has mode {mode:04o}; expected 0700.", dir.display()),
                    )
                    .with_evidence("path", dir.display().to_string())
                    .with_evidence("mode", format!("{mode:04o}"))
                    .with_evidence("expected_mode", "0700")
                    .with_remediation("Run `aid doctor --fix` or `chmod 0700` on the directory.")
                    .with_repair(repair::FIX_CONFIG_DIR_PERMISSIONS);
                }
                CheckResult::pass(
                    "filesystem.config_dir",
                    Category::Filesystem,
                    "Configuration directory",
                    format!("{} (mode {mode:04o}).", dir.display()),
                )
                .with_evidence("path", dir.display().to_string())
                .with_evidence("mode", format!("{mode:04o}"))
            }
            #[cfg(not(unix))]
            {
                let _ = meta;
                CheckResult::pass(
                    "filesystem.config_dir",
                    Category::Filesystem,
                    "Configuration directory",
                    format!("{} exists.", dir.display()),
                )
                .with_evidence("path", dir.display().to_string())
            }
        }
    }
}

fn check_temp_files(dir: &std::path::Path) -> CheckResult {
    let Ok(meta) = fs::symlink_metadata(dir) else {
        return CheckResult::pass(
            "filesystem.temp_files",
            Category::Filesystem,
            "Temporary files",
            "No leftover temporary files.",
        );
    };
    if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
        return CheckResult::skipped(
            "filesystem.temp_files",
            Category::Filesystem,
            "Temporary files",
            "Skipped because configuration directory is not a regular directory.",
        );
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return CheckResult::warning(
            "filesystem.temp_files",
            Category::Filesystem,
            "Temporary files",
            "Could not list configuration directory.",
        );
    };
    let mut temps = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if name.ends_with(".tmp") {
            temps.push(name);
        }
    }
    if temps.is_empty() {
        CheckResult::pass(
            "filesystem.temp_files",
            Category::Filesystem,
            "Temporary files",
            "No leftover temporary files.",
        )
    } else {
        temps.sort();
        CheckResult::warning(
            "filesystem.temp_files",
            Category::Filesystem,
            "Temporary files",
            format!(
                "{} leftover *.tmp file(s) in configuration directory.",
                temps.len()
            ),
        )
        .with_evidence("count", temps.len())
        .with_evidence("files", temps.join(", "))
        .with_remediation("Run `aid doctor --fix` or `aid cache clean --all`.")
        .with_repair(repair::CLEAN_STALE_TEMP_FILES)
    }
}

fn check_project_config_perms(path: &std::path::Path) -> CheckResult {
    match fs::symlink_metadata(path) {
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => CheckResult::skipped(
            "filesystem.project_config_permissions",
            Category::Filesystem,
            "Project config permissions",
            "No .aid.json in the current directory.",
        ),
        Err(err) => CheckResult::fail(
            "filesystem.project_config_permissions",
            Category::Filesystem,
            "Project config permissions",
            format!("Could not inspect {CONFIG_FILE}: {err}"),
        ),
        Ok(meta) if meta.file_type().is_symlink() || !meta.file_type().is_file() => {
            CheckResult::fail(
                "filesystem.project_config_permissions",
                Category::Filesystem,
                "Project config permissions",
                format!("{CONFIG_FILE} is a symlink or not a regular file."),
            )
            .with_remediation("Replace .aid.json with a regular file.")
        }
        Ok(meta) => {
            #[cfg(unix)]
            {
                let mode = super::unix_mode(&meta);
                if mode & 0o077 != 0 {
                    return CheckResult::warning(
                        "filesystem.project_config_permissions",
                        Category::Filesystem,
                        "Project config permissions",
                        format!("{CONFIG_FILE} has mode {mode:04o}; expected 0600."),
                    )
                    .with_evidence("mode", format!("{mode:04o}"))
                    .with_evidence("expected_mode", "0600")
                    .with_remediation("Run `aid doctor --fix` or `chmod 0600 .aid.json`.")
                    .with_repair(repair::FIX_PROJECT_CONFIG_PERMISSIONS);
                }
                CheckResult::pass(
                    "filesystem.project_config_permissions",
                    Category::Filesystem,
                    "Project config permissions",
                    format!("{CONFIG_FILE} (mode {mode:04o})."),
                )
                .with_evidence("mode", format!("{mode:04o}"))
            }
            #[cfg(not(unix))]
            {
                let _ = meta;
                CheckResult::pass(
                    "filesystem.project_config_permissions",
                    Category::Filesystem,
                    "Project config permissions",
                    format!("{CONFIG_FILE} is a regular file."),
                )
            }
        }
    }
}
