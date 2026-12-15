//! `aid network diagnose` — DNS, proxy, TCP, TLS, and API reachability checks.
//!
//! Strictly read-only. Redacts all proxy credentials and never prints tokens.

use std::net::{TcpStream, ToSocketAddrs};
use std::time::{Duration, Instant};

use serde::Serialize;
use serde_json::{json, Value};
use url::Url;

use crate::auth::token::{self, TokenInspection};
use crate::config::{paths, Config};
use crate::error::{AidError, ErrorKind, Result};
use crate::http::{proxy_from_env, HttpError, Request};
use crate::terminal::{bold, dim, faint, glyph, green, heading, json_output, red, text};
use crate::util;

const USAGE: &str = "Usage: aid network diagnose [--host <url>] [--timeout <ms>] [--json]";
const PROBE_BODY_LIMIT: usize = 512 * 1024;

#[derive(Debug, Clone, Serialize)]
struct NetCheck {
    id: &'static str,
    title: &'static str,
    status: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    latency_ms: Option<u64>,
    message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    remediation: Option<String>,
}

pub fn run(argv: &[String]) -> Result<()> {
    let Some(first) = argv.first().map(String::as_str) else {
        print_help();
        return Err(AidError::with_kind(ErrorKind::Usage, USAGE));
    };
    if matches!(first, "--help" | "-h" | "help") {
        print_help();
        return Ok(());
    }
    if first != "diagnose" {
        return Err(AidError::with_kind(
            ErrorKind::Usage,
            format!("Unknown network subcommand: {first}\n{USAGE}"),
        ));
    }
    run_diagnose(&argv[1..])
}

fn print_help() {
    println!(
        "\
{USAGE}

SUBCOMMANDS
  diagnose [--host <url>] [--timeout <ms>] [--json]
      Check URL validity, proxy settings, DNS, TCP connectivity, TLS/HTTPS discovery,
      and API reachability (all credentials are redacted)."
    );
}

fn run_diagnose(argv: &[String]) -> Result<()> {
    let mut host_override: Option<String> = None;
    let mut timeout_ms: Option<u64> = None;
    let mut as_json = false;
    let mut i = 0;
    while i < argv.len() {
        match argv[i].as_str() {
            "--help" | "-h" => {
                print_help();
                return Ok(());
            }
            "--json" => as_json = true,
            "--host" => {
                let Some(val) = argv.get(i + 1) else {
                    return Err(AidError::with_kind(
                        ErrorKind::Usage,
                        format!("--host requires a value.\n{USAGE}"),
                    ));
                };
                host_override = Some(val.clone());
                i += 1;
            }
            "--timeout" => {
                let Some(val) = argv.get(i + 1) else {
                    return Err(AidError::with_kind(
                        ErrorKind::Usage,
                        format!("--timeout requires a value in milliseconds.\n{USAGE}"),
                    ));
                };
                let parsed = val.trim().parse::<u64>().ok().filter(|v| *v > 0);
                let Some(ms) = parsed else {
                    return Err(AidError::with_kind(
                        ErrorKind::ConfigInvalid,
                        format!("Invalid --timeout `{val}`. Expected a positive integer (ms)."),
                    ));
                };
                timeout_ms = Some(ms);
                i += 1;
            }
            other => {
                return Err(AidError::with_kind(
                    ErrorKind::Usage,
                    format!("Unknown flag: {other}\n{USAGE}"),
                ));
            }
        }
        i += 1;
    }

    let config = Config::from_env()?;
    let target = match host_override {
        Some(raw) => crate::config::normalize_issuer(&raw)?,
        None => config.issuer.clone(),
    };
    let timeout = Duration::from_millis(timeout_ms.unwrap_or(5_000)).min(Duration::from_secs(30));
    let parsed_url =
        Url::parse(&target).map_err(|_| AidError::new("Target URL must be a valid URL."))?;
    let host = parsed_url.host_str().unwrap_or_default().to_string();
    let port = parsed_url.port_or_known_default().unwrap_or(443);

    let mut checks = Vec::new();
    checks.push(NetCheck {
        id: "network.url",
        title: "Target URL",
        status: "pass",
        latency_ms: None,
        message: format!("{target} (scheme: {}, port: {port})", parsed_url.scheme()),
        remediation: None,
    });

    // Proxy evaluation (credentials redacted).
    let proxy_keys = [
        "HTTPS_PROXY",
        "https_proxy",
        "HTTP_PROXY",
        "http_proxy",
        "ALL_PROXY",
        "all_proxy",
    ];
    let configured_proxy = proxy_keys.iter().find_map(|key| {
        std::env::var(key)
            .ok()
            .map(|v| v.trim().to_string())
            .filter(|v| !v.is_empty())
            .map(|v| (*key, v))
    });
    let proxy_active = proxy_from_env(&target).is_some();
    let proxy_check = match (&configured_proxy, proxy_active) {
        (Some((key, raw)), true) => {
            let safe =
                util::redact_url_credentials(raw).unwrap_or_else(|| "[REDACTED]".to_string());
            NetCheck {
                id: "network.proxy",
                title: "Proxy routing",
                status: "pass",
                latency_ms: None,
                message: format!("Requests route via {key} ({safe})."),
                remediation: None,
            }
        }
        (Some((key, raw)), false) => match Url::parse(raw) {
            Ok(u) if matches!(u.scheme(), "http" | "https" | "socks5" | "socks5h") => NetCheck {
                id: "network.proxy",
                title: "Proxy routing",
                status: "pass",
                latency_ms: None,
                message: format!(
                    "Direct connection ({key} is set, but bypassed for {host} via NO_PROXY or loopback)."
                ),
                remediation: None,
            },
            _ => NetCheck {
                id: "network.proxy",
                title: "Proxy routing",
                status: "fail",
                latency_ms: None,
                message: format!("Invalid proxy configuration in {key}."),
                remediation: Some(
                    "Fix HTTPS_PROXY/HTTP_PROXY/ALL_PROXY or unset the invalid variable."
                        .to_string(),
                ),
            },
        },
        (None, _) => NetCheck {
            id: "network.proxy",
            title: "Proxy routing",
            status: "pass",
            latency_ms: None,
            message: "Direct connection (no proxy environment variable configured).".to_string(),
            remediation: None,
        },
    };
    checks.push(proxy_check);

    // DNS resolution.
    let mut resolved_addrs = Vec::new();
    let dns_check = if proxy_active {
        NetCheck {
            id: "network.dns",
            title: "DNS resolution",
            status: "skipped",
            latency_ms: None,
            message: "Skipped direct DNS lookup because an HTTP proxy is active.".to_string(),
            remediation: None,
        }
    } else {
        let started = Instant::now();
        match (host.as_str(), port).to_socket_addrs() {
            Ok(iter) => {
                let addrs: Vec<_> = iter.collect();
                let ms = started.elapsed().as_millis() as u64;
                if addrs.is_empty() {
                    NetCheck {
                        id: "network.dns",
                        title: "DNS resolution",
                        status: "fail",
                        latency_ms: Some(ms),
                        message: format!("DNS returned no addresses for {host}."),
                        remediation: Some("Verify hostname spelling and DNS resolver.".to_string()),
                    }
                } else {
                    let preview: Vec<String> =
                        addrs.iter().take(4).map(|a| a.ip().to_string()).collect();
                    resolved_addrs = addrs;
                    NetCheck {
                        id: "network.dns",
                        title: "DNS resolution",
                        status: "pass",
                        latency_ms: Some(ms),
                        message: format!(
                            "Resolved {host} to {} ({}ms).",
                            preview.join(", "),
                            ms
                        ),
                        remediation: None,
                    }
                }
            }
            Err(err) => NetCheck {
                id: "network.dns",
                title: "DNS resolution",
                status: "fail",
                latency_ms: Some(started.elapsed().as_millis() as u64),
                message: format!("Could not resolve {host}: {err}"),
                remediation: Some("Check DNS settings, VPN, or internet connectivity.".to_string()),
            },
        }
    };
    checks.push(dns_check);

    // TCP connectivity.
    let tcp_check = if proxy_active {
        NetCheck {
            id: "network.tcp",
            title: "TCP connectivity",
            status: "skipped",
            latency_ms: None,
            message: "Skipped direct TCP connect because an HTTP proxy is active.".to_string(),
            remediation: None,
        }
    } else if let Some(&addr) = resolved_addrs.first() {
        let started = Instant::now();
        match TcpStream::connect_timeout(&addr, timeout) {
            Ok(_) => {
                let ms = started.elapsed().as_millis() as u64;
                NetCheck {
                    id: "network.tcp",
                    title: "TCP connectivity",
                    status: "pass",
                    latency_ms: Some(ms),
                    message: format!("Connected to {addr} ({ms}ms)."),
                    remediation: None,
                }
            }
            Err(err) => NetCheck {
                id: "network.tcp",
                title: "TCP connectivity",
                status: "fail",
                latency_ms: Some(started.elapsed().as_millis() as u64),
                message: format!("TCP connect to {addr} failed: {err}"),
                remediation: Some(
                    "Check firewall rules, port, and server availability.".to_string(),
                ),
            },
        }
    } else {
        NetCheck {
            id: "network.tcp",
            title: "TCP connectivity",
            status: "skipped",
            latency_ms: None,
            message: "Skipped because DNS resolution failed.".to_string(),
            remediation: None,
        }
    };
    checks.push(tcp_check);

    // TLS / OIDC discovery probe.
    let discovery_url = format!("{target}/.well-known/openid-configuration");
    let started = Instant::now();
    let mut req = Request::new("GET", &discovery_url, timeout).header("accept", "application/json");
    req.body_limit = PROBE_BODY_LIMIT;
    let tls_check = match req.send() {
        Ok(resp) => {
            let ms = started.elapsed().as_millis() as u64;
            let tls_note = if parsed_url.scheme() == "https" {
                "TLS verified (webpki-roots)"
            } else {
                "loopback HTTP"
            };
            let is_json = serde_json::from_slice::<Value>(&resp.body)
                .map(|v| v.is_object())
                .unwrap_or(false);
            if (200..300).contains(&resp.status) {
                NetCheck {
                    id: "network.tls_discovery",
                    title: "TLS & discovery",
                    status: if is_json { "pass" } else { "warning" },
                    latency_ms: Some(ms),
                    message: format!(
                        "{tls_note}; discovery returned HTTP {} ({ms}ms){}.",
                        resp.status,
                        if is_json { "" } else { " (non-JSON body)" }
                    ),
                    remediation: if is_json {
                        None
                    } else {
                        Some("Verify AIDC_ISSUER points to a valid OIDC issuer.".to_string())
                    },
                }
            } else {
                NetCheck {
                    id: "network.tls_discovery",
                    title: "TLS & discovery",
                    status: "warning",
                    latency_ms: Some(ms),
                    message: format!(
                        "{tls_note}; discovery returned HTTP {} ({ms}ms).",
                        resp.status
                    ),
                    remediation: Some(
                        "Confirm the issuer supports /.well-known/openid-configuration.".to_string(),
                    ),
                }
            }
        }
        Err(HttpError::Timeout) => NetCheck {
            id: "network.tls_discovery",
            title: "TLS & discovery",
            status: "fail",
            latency_ms: Some(started.elapsed().as_millis() as u64),
            message: format!(
                "Timed out after {}s waiting for discovery response.",
                util::js_seconds(timeout.as_millis() as u64)
            ),
            remediation: Some("Increase --timeout or AIDC_REQUEST_TIMEOUT_MS.".to_string()),
        },
        Err(err) => NetCheck {
            id: "network.tls_discovery",
            title: "TLS & discovery",
            status: "fail",
            latency_ms: Some(started.elapsed().as_millis() as u64),
            message: format!("HTTP/TLS probe failed: {err}"),
            remediation: Some(
                "Check TLS certificates (corporate MITM proxies are not trusted by bundled webpki-roots)."
                    .to_string(),
            ),
        },
    };
    checks.push(tls_check);

    // Optional read-only API /me reachability check if signed in for this issuer.
    let api_check = match paths::tokens_file().ok().map(|p| token::inspect_from(&p)) {
        Some(TokenInspection::Valid(tokens)) if tokens.belongs_to(&target) => {
            let me_url = format!("{target}/me");
            let started = Instant::now();
            let mut req = Request::new("GET", &me_url, timeout)
                .header("accept", "application/json")
                .header("authorization", format!("Bearer {}", tokens.access_token));
            req.body_limit = PROBE_BODY_LIMIT;
            match req.send() {
                Ok(resp) if (200..300).contains(&resp.status) => NetCheck {
                    id: "network.api",
                    title: "API reachability",
                    status: "pass",
                    latency_ms: Some(started.elapsed().as_millis() as u64),
                    message: format!("/me reachable and authenticated (HTTP {}).", resp.status),
                    remediation: None,
                },
                Ok(resp) => NetCheck {
                    id: "network.api",
                    title: "API reachability",
                    status: if resp.status == 401 { "warning" } else { "fail" },
                    latency_ms: Some(started.elapsed().as_millis() as u64),
                    message: format!("/me returned HTTP {}.", resp.status),
                    remediation: if resp.status == 401 {
                        Some("Session rejected; run `aid login` to refresh.".to_string())
                    } else {
                        Some("Check API service status.".to_string())
                    },
                },
                Err(err) => NetCheck {
                    id: "network.api",
                    title: "API reachability",
                    status: "fail",
                    latency_ms: Some(started.elapsed().as_millis() as u64),
                    message: format!("/me request failed: {err}"),
                    remediation: Some("Verify network connectivity to the issuer API.".to_string()),
                },
            }
        }
        _ => NetCheck {
            id: "network.api",
            title: "API reachability",
            status: "skipped",
            latency_ms: None,
            message: "Skipped (no local session matching target issuer).".to_string(),
            remediation: None,
        },
    };
    checks.push(api_check);

    let passed = checks.iter().filter(|c| c.status == "pass").count();
    let warnings = checks.iter().filter(|c| c.status == "warning").count();
    let failed = checks.iter().filter(|c| c.status == "fail").count();
    let skipped = checks.iter().filter(|c| c.status == "skipped").count();
    let healthy = failed == 0;

    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "target": target,
            "healthy": healthy,
            "summary": {
                "total": checks.len(),
                "passed": passed,
                "warnings": warnings,
                "failed": failed,
                "skipped": skipped,
            },
            "checks": checks,
        }));
    } else {
        heading("NETWORK DIAGNOSTICS");
        for check in &checks {
            let mark = match check.status {
                "pass" => green(glyph("✓", "[ok]")),
                "warning" => bold(glyph("!", "[warn]")),
                "fail" => red(glyph("✗", "[fail]")),
                _ => faint(glyph("–", "[-]")),
            };
            println!("  {mark} {}  {}", bold(check.title), text(&check.message));
            if let Some(fix) = &check.remediation {
                println!("      {} {}", dim("Fix:"), dim(fix));
            }
        }
        println!(
            "\n  {} {passed} passed, {warnings} warning(s), {failed} failed, {skipped} skipped\n",
            dim("SUMMARY")
        );
    }

    if healthy {
        Ok(())
    } else {
        Err(AidError::silent())
    }
}
