//! Minimal synchronous HTTP helper built on `ureq`.
//!
//! One place owns the three security-relevant transport decisions:
//! * a hard deadline that also covers response-body reads,
//! * redirects disabled (a 3xx is surfaced as an error, never followed), and
//! * a bounded response body so a hostile server cannot exhaust memory.

use std::io::Read;
use std::net::IpAddr;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

const MAX_POOLED_AGENTS: usize = 8;

/// Default User-Agent header sent on unauthenticated GitHub/release requests.
pub const USER_AGENT: &str = concat!("aid-cli/", env!("CARGO_PKG_VERSION"));

#[derive(Debug)]
pub struct RawResponse {
    pub status: u16,
    pub content_type: Option<String>,
    pub body: Vec<u8>,
}

#[derive(Debug)]
pub enum HttpError {
    /// The request or response read exceeded the configured deadline.
    Timeout,
    /// A redirect that must not be followed (or that exceeded its budget).
    /// The reason is user-facing and never contains credentials.
    Redirect(String),
    /// Any other transport-level failure.
    Transport(String),
    /// The response body exceeded the configured limit. The body is discarded,
    /// never returned truncated.
    BodyTooLarge(usize),
}

impl std::fmt::Display for HttpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            HttpError::Timeout => write!(f, "request timed out"),
            HttpError::Redirect(reason) => write!(f, "{reason}"),
            HttpError::Transport(message) => write!(f, "{message}"),
            HttpError::BodyTooLarge(limit) => {
                write!(f, "response body exceeded the {limit}-byte limit")
            }
        }
    }
}

pub const DEFAULT_BODY_LIMIT: usize = 8 * 1024 * 1024;

pub struct Request<'a> {
    pub method: &'a str,
    pub url: &'a str,
    pub headers: Vec<(String, String)>,
    pub body: Option<(&'a str, Vec<u8>)>,
    pub timeout: Duration,
    pub body_limit: usize,
    /// Number of redirects to follow. `None` (the default) refuses them: every
    /// request that carries a credential must never be redirected. Unauthenticated
    /// downloads (the SDK artifact, which GitHub serves via a CDN redirect) opt in
    /// with a small bound and stay protected by the pinned SHA-256.
    pub redirects: Option<u32>,
}

impl<'a> Request<'a> {
    pub fn new(method: &'a str, url: &'a str, timeout: Duration) -> Self {
        Self {
            method,
            url,
            headers: Vec::new(),
            body: None,
            timeout,
            body_limit: DEFAULT_BODY_LIMIT,
            redirects: None,
        }
    }

    /// Follow at most `max` redirects (unauthenticated downloads only).
    pub fn follow_redirects(mut self, max: u32) -> Self {
        self.redirects = Some(max);
        self
    }

    /// Override the maximum response body size in bytes.
    pub fn body_limit(mut self, limit: usize) -> Self {
        self.body_limit = limit;
        self
    }

    pub fn header(mut self, name: &str, value: impl Into<String>) -> Self {
        self.headers.push((name.to_string(), value.into()));
        self
    }

    pub fn form(self, body: String) -> Self {
        let mut request = self.header("content-type", "application/x-www-form-urlencoded");
        request.body = Some(("application/x-www-form-urlencoded", body.into_bytes()));
        request
    }

    pub fn json(self, body: Vec<u8>) -> Self {
        let mut request = self.header("content-type", "application/json");
        request.body = Some(("application/json", body));
        request
    }

    /// Execute the request.
    ///
    /// Redirects are followed manually (the agent never follows them), so the
    /// CLI controls every hop: the budget, the scheme, the method and body, and
    /// which headers travel with the request. See [`SENSITIVE_HEADERS`] and
    /// [`CROSS_ORIGIN_HEADERS`] for the header policy.
    ///
    /// Only 301, 302, 303, 307 and 308 are followed. Other 3xx responses (such as
    /// 300 or 304) are returned to the caller as ordinary responses.
    pub fn send(self) -> Result<RawResponse, HttpError> {
        let max_redirects = self.redirects.unwrap_or(0);
        let mut url = self.url.to_string();
        let mut method = self.method.to_string();
        let mut headers = self.headers.clone();
        let mut body: Option<(String, Vec<u8>)> = self
            .body
            .as_ref()
            .map(|(ct, bytes)| ((*ct).to_string(), bytes.clone()));
        let deadline = Instant::now() + self.timeout;
        let mut hops = 0u32;
        if body.is_none() {
            // A request without a body must not announce one.
            without_body_headers(&mut headers);
        }

        loop {
            let remaining = deadline
                .checked_duration_since(Instant::now())
                .filter(|duration| !duration.is_zero())
                .ok_or(HttpError::Timeout)?;
            let (response, location) =
                self.send_once(&url, &method, &headers, body.as_ref(), remaining)?;

            if !is_followable_redirect(response.status) {
                return Ok(response);
            }

            let Some(location) = location else {
                return Err(HttpError::Redirect(
                    "the server redirected without a location header".to_string(),
                ));
            };
            if hops >= max_redirects {
                return Err(HttpError::Redirect(format!(
                    "refusing to follow more than {max_redirects} redirects"
                )));
            }

            let next = redirect_target(&url, &location)?;
            let cross_origin = !same_origin(&url, &next);
            hops += 1;

            // Method: 301/302 turn a POST into a GET, 303 turns anything but a
            // HEAD into a GET, and both drop the body. 307/308 keep the method
            // and the body, so the body may only be resent to the same origin.
            let becomes_get = match response.status {
                301 | 302 => method == "POST",
                303 => method != "HEAD",
                _ => false,
            };
            if becomes_get {
                method = "GET".to_string();
                body = None;
                without_body_headers(&mut headers);
            } else if body.is_some() && cross_origin {
                return Err(HttpError::Redirect(
                    "refusing to resend a request body to a different origin".to_string(),
                ));
            }

            // Headers: credentials never travel on any redirect. Across origins
            // only an explicit allowlist of non-sensitive headers is kept, so
            // custom authentication headers are dropped even when their names are
            // not known in advance.
            strip_sensitive_headers(&mut headers);
            if cross_origin {
                keep_cross_origin_headers(&mut headers);
            }

            url = next;
        }
    }

    fn send_once(
        &self,
        url: &str,
        method: &str,
        headers: &[(String, String)],
        body: Option<&(String, Vec<u8>)>,
        timeout: Duration,
    ) -> Result<(RawResponse, Option<String>), HttpError> {
        let agent = pooled_agent(url)?;

        let mut request = agent.request(method, url).timeout(timeout);
        if let Some(authorization) = proxy_authorization(url) {
            request = request.set("proxy-authorization", &authorization);
        }
        for (name, value) in headers {
            request = request.set(name, value);
        }

        let result = match body {
            Some((content_type, bytes)) => {
                request.set("content-type", content_type).send_bytes(bytes)
            }
            None => request.call(),
        };

        let response = match result {
            Ok(response) => response,
            Err(ureq::Error::Status(_status, response)) => response,
            Err(ureq::Error::Transport(transport)) => return Err(classify(&transport)),
        };

        let status = response.status();
        let location = response.header("location").map(str::to_string);
        let content_type = response.header("content-type").map(str::to_string);

        if is_followable_redirect(status) {
            // A redirect that will be followed has no body the caller needs.
            // Non-followable 3xx responses (300, 304, ...) fall through and are
            // read like any other response, within the body limit.
            return Ok((
                RawResponse {
                    status,
                    content_type,
                    body: Vec::new(),
                },
                location,
            ));
        }

        // Read one byte past the limit so an oversized body is detected
        // rather than silently truncated.
        let limit = self.body_limit;
        let mut body = Vec::new();
        let mut reader = response
            .into_reader()
            .take((limit as u64).saturating_add(1));
        match reader.read_to_end(&mut body) {
            Ok(_) => {}
            Err(err) if io_error_is_timeout(&err) || is_timeout(&err.to_string()) => {
                return Err(HttpError::Timeout);
            }
            Err(err) => return Err(HttpError::Transport(err.to_string())),
        }
        if body.len() > limit {
            return Err(HttpError::BodyTooLarge(limit));
        }

        Ok((
            RawResponse {
                status,
                content_type,
                body,
            },
            None,
        ))
    }
}

/// Whether a release or asset URL may be fetched: HTTPS to any host, or plain
/// HTTP only to the exact loopback address `127.0.0.1` (used by tests and local
/// mirrors). Embedded credentials are always refused.
pub fn is_permitted_download_url(raw: &str) -> bool {
    let Ok(url) = url::Url::parse(raw) else {
        return false;
    };
    if !url.username().is_empty() || url.password().is_some() {
        return false;
    }
    match url.scheme() {
        "https" => true,
        "http" => url.host_str() == Some("127.0.0.1"),
        _ => false,
    }
}

/// Resolve a `Location` header, refusing anything that would downgrade the
/// connection or leave an https origin for plain http.
pub fn redirect_target(current: &str, location: &str) -> Result<String, HttpError> {
    let base = url::Url::parse(current)
        .map_err(|_| HttpError::Redirect("the request URL was invalid".to_string()))?;
    let target = base
        .join(location.trim())
        .map_err(|_| HttpError::Redirect("the redirect location was invalid".to_string()))?;

    if !target.username().is_empty() || target.password().is_some() {
        return Err(HttpError::Redirect(
            "refusing to follow a redirect to a URL with embedded credentials".to_string(),
        ));
    }

    let target_host = target.host_str().unwrap_or_default();
    let target_is_loopback = matches!(target_host, "localhost" | "127.0.0.1" | "::1" | "[::1]");
    let allowed = target.scheme() == "https"
        || (target.scheme() == "http" && base.scheme() == "http" && target_is_loopback);

    if !allowed {
        return Err(HttpError::Redirect(format!(
            "refusing to follow a redirect from {} to {}",
            base.scheme(),
            target.scheme()
        )));
    }
    Ok(target.to_string())
}

/// Headers that carry credentials or session state. These are removed on every
/// redirect, including same-origin ones.
pub const SENSITIVE_HEADERS: &[&str] = &[
    "authorization",
    "proxy-authorization",
    "cookie",
    "x-api-key",
    "api-key",
    "x-auth-token",
    "x-access-token",
];

/// The only headers forwarded to a different origin. Everything else is dropped,
/// including custom headers whose names are not listed in [`SENSITIVE_HEADERS`].
pub const CROSS_ORIGIN_HEADERS: &[&str] =
    &["accept", "accept-encoding", "accept-language", "user-agent"];

fn is_followable_redirect(status: u16) -> bool {
    matches!(status, 301 | 302 | 303 | 307 | 308)
}

/// Same scheme, host and effective port. Unparseable URLs count as cross-origin.
fn same_origin(a: &str, b: &str) -> bool {
    match (url::Url::parse(a), url::Url::parse(b)) {
        (Ok(a), Ok(b)) => {
            a.scheme() == b.scheme()
                && a.host_str() == b.host_str()
                && a.port_or_known_default() == b.port_or_known_default()
        }
        _ => false,
    }
}

/// Entity headers describe a body. They are removed together with the body, so
/// a request sent without one never carries a stale `content-length` (which
/// would make the server wait for bytes that never arrive).
const BODY_HEADERS: &[&str] = &[
    "content-type",
    "content-length",
    "content-encoding",
    "transfer-encoding",
];

fn without_body_headers(headers: &mut Vec<(String, String)>) {
    headers.retain(|(name, _)| {
        !BODY_HEADERS
            .iter()
            .any(|entity| name.eq_ignore_ascii_case(entity))
    });
}

fn strip_sensitive_headers(headers: &mut Vec<(String, String)>) {
    headers.retain(|(name, _)| !is_sensitive(name));
}

fn keep_cross_origin_headers(headers: &mut Vec<(String, String)>) {
    headers.retain(|(name, _)| {
        CROSS_ORIGIN_HEADERS
            .iter()
            .any(|allowed| name.eq_ignore_ascii_case(allowed))
    });
}

fn is_sensitive(name: &str) -> bool {
    SENSITIVE_HEADERS
        .iter()
        .any(|sensitive| name.eq_ignore_ascii_case(sensitive))
}

/// Return a cached `ureq::Agent` keyed by the effective proxy URL so repeated
/// requests reuse the TLS configuration and keep-alive connection pool.
fn pooled_agent(url: &str) -> Result<ureq::Agent, HttpError> {
    type AgentPool = Vec<(Option<String>, ureq::Agent)>;
    static POOL: OnceLock<Mutex<AgentPool>> = OnceLock::new();
    let key = proxy_setting(url);

    let pool = POOL.get_or_init(|| Mutex::new(Vec::new()));
    if let Ok(guard) = pool.lock() {
        if let Some((_, agent)) = guard.iter().find(|(cached, _)| *cached == key) {
            return Ok(agent.clone());
        }
    }

    let mut builder = ureq::AgentBuilder::new().redirects(0);
    if let Some(proxy) = resolve_proxy(url)? {
        builder = builder.proxy(proxy);
    }
    let agent = builder.build();

    if let Ok(mut guard) = pool.lock() {
        if !guard.iter().any(|(cached, _)| *cached == key) {
            if guard.len() >= MAX_POOLED_AGENTS {
                guard.remove(0);
            }
            guard.push((key, agent.clone()));
        }
    }
    Ok(agent)
}

/// Build a proxy from `HTTPS_PROXY` / `HTTP_PROXY` (and their lowercase forms).
///
/// Loopback targets and hosts listed in `NO_PROXY` bypass the proxy, so a local
/// issuer (and the test suite) keeps working on a proxied machine.
pub fn proxy_from_env(url: &str) -> Option<ureq::Proxy> {
    resolve_proxy(url).ok().flatten()
}

/// Resolve the proxy for `url`. A configured but invalid proxy is an error:
/// silently connecting directly would bypass the proxy the user asked for.
fn resolve_proxy(url: &str) -> Result<Option<ureq::Proxy>, HttpError> {
    let Some(raw) = proxy_setting(url) else {
        return Ok(None);
    };
    // The proxy URL may carry credentials, so the error deliberately omits it.
    let invalid = || {
        HttpError::Transport("the HTTP proxy URL in HTTPS_PROXY/HTTP_PROXY is invalid".to_string())
    };
    if url::Url::parse(&raw).is_err() {
        return Err(invalid());
    }
    ureq::Proxy::new(&raw).map(Some).map_err(|_| invalid())
}

/// The raw proxy URL that applies to `url`, or `None` when it goes direct.
fn proxy_setting(url: &str) -> Option<String> {
    let parsed = url::Url::parse(url).ok()?;
    let host = parsed.host_str()?;
    let loopback = matches!(host, "localhost" | "127.0.0.1" | "::1" | "[::1]");
    let port = parsed.port_or_known_default().unwrap_or(0);
    if loopback || no_proxy_matches(host, port) {
        return None;
    }
    let candidates: [&str; 2] = if url.starts_with("https://") {
        ["HTTPS_PROXY", "https_proxy"]
    } else {
        ["HTTP_PROXY", "http_proxy"]
    };
    candidates.iter().find_map(|name| {
        std::env::var(name)
            .ok()
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty())
    })
}

/// `Proxy-Authorization` for a plain-HTTP request sent through a proxy.
///
/// ureq only sends proxy credentials on HTTPS CONNECT tunnels. For `http://`
/// targets the request goes through the proxy in the clear, so the header is
/// added here. It is never added for `https://`: inside a tunnel it would reach
/// the origin server.
fn proxy_authorization(url: &str) -> Option<String> {
    if !url.starts_with("http://") {
        return None;
    }
    let raw = proxy_setting(url)?;
    let proxy = url::Url::parse(&raw).ok()?;
    if proxy.username().is_empty() {
        return None;
    }
    let user = percent_decode(proxy.username());
    let password = percent_decode(proxy.password().unwrap_or(""));
    Some(format!(
        "Basic {}",
        base64_encode(format!("{user}:{password}").as_bytes())
    ))
}

/// Standard base64 with padding (RFC 4648).
fn base64_encode(input: &[u8]) -> String {
    crate::util::base64_encode(input)
}

/// True when `NO_PROXY` / `no_proxy` lists this host and port.
fn no_proxy_matches(host: &str, port: u16) -> bool {
    let Some(list) = std::env::var("NO_PROXY")
        .ok()
        .filter(|value| !value.trim().is_empty())
        .or_else(|| {
            std::env::var("no_proxy")
                .ok()
                .filter(|value| !value.trim().is_empty())
        })
    else {
        return false;
    };
    no_proxy_list_matches(&list, host, port)
}

/// Match `host:port` against a `NO_PROXY` list.
///
/// Entries may be `*`, a host or domain (`example.com`, `.example.com`), a
/// `host:port`, an IP address, or a CIDR block (`10.0.0.0/8`, `fd00::/8`).
/// Domains match themselves and their subdomains; IP addresses match exactly.
pub(crate) fn no_proxy_list_matches(list: &str, host: &str, port: u16) -> bool {
    let host = host
        .trim_start_matches('[')
        .trim_end_matches(']')
        .to_ascii_lowercase();
    let host_ip = host.parse::<IpAddr>().ok();

    list.split(',')
        .map(|entry| entry.trim().to_ascii_lowercase())
        .filter(|entry| !entry.is_empty())
        .any(|entry| {
            if entry == "*" {
                return true;
            }
            if let Some((network, prefix)) = entry.split_once('/') {
                let network = network.trim_start_matches('[').trim_end_matches(']');
                return match (network.parse::<IpAddr>(), prefix.parse::<u8>(), host_ip) {
                    (Ok(network), Ok(prefix), Some(ip)) => cidr_contains(network, prefix, ip),
                    _ => false,
                };
            }
            let (entry_host, entry_port) = split_host_port(&entry);
            if entry_port.is_some_and(|wanted| wanted != port) {
                return false;
            }
            if entry_host.parse::<IpAddr>().is_ok() {
                return host == entry_host;
            }
            // Domain suffix rules never apply to an IP literal host.
            if host_ip.is_some() {
                return false;
            }
            let domain = entry_host.trim_start_matches('.');
            !domain.is_empty() && (host == domain || host.ends_with(&format!(".{domain}")))
        })
}

/// Split `host`, `host:port`, `[v6]` or `[v6]:port` into host and optional port.
/// A bare IPv6 address (which contains colons) is returned whole.
fn split_host_port(entry: &str) -> (&str, Option<u16>) {
    if let Some(rest) = entry.strip_prefix('[') {
        if let Some((inside, after)) = rest.split_once(']') {
            let port = after.strip_prefix(':').and_then(|p| p.parse::<u16>().ok());
            return (inside, port);
        }
        return (entry, None);
    }
    if entry.parse::<IpAddr>().is_ok() {
        return (entry, None);
    }
    match entry.rsplit_once(':') {
        Some((host, port)) => match port.parse::<u16>() {
            Ok(port) => (host, Some(port)),
            Err(_) => (entry, None),
        },
        None => (entry, None),
    }
}

fn cidr_contains(network: IpAddr, prefix: u8, ip: IpAddr) -> bool {
    match (network, ip) {
        (IpAddr::V4(network), IpAddr::V4(ip)) if prefix <= 32 => {
            let mask = if prefix == 0 {
                0
            } else {
                u32::MAX << (32 - prefix)
            };
            u32::from(network) & mask == u32::from(ip) & mask
        }
        (IpAddr::V6(network), IpAddr::V6(ip)) if prefix <= 128 => {
            let mask = if prefix == 0 {
                0
            } else {
                u128::MAX << (128 - prefix)
            };
            u128::from(network) & mask == u128::from(ip) & mask
        }
        _ => false,
    }
}

fn classify(transport: &ureq::Transport) -> HttpError {
    // `message()` is often empty for I/O failures, so the rendered error (which
    // includes the underlying cause) is the reliable signal here.
    let message = transport
        .message()
        .map(str::to_string)
        .unwrap_or_else(|| transport.to_string());
    let source = std::error::Error::source(transport)
        .map(|error| error.to_string())
        .unwrap_or_default();

    if is_timeout(&message) || is_timeout(&source) || error_chain_is_timeout(transport) {
        return HttpError::Timeout;
    }
    if matches!(transport.kind(), ureq::ErrorKind::TooManyRedirects)
        || message.to_lowercase().contains("redirect")
    {
        return HttpError::Redirect("the server redirected unexpectedly".to_string());
    }
    // Transport messages can embed the request or proxy URL; redact before it
    // reaches the terminal.
    HttpError::Transport(crate::api::errors::sanitize_detail(&message))
}

fn io_error_is_timeout(err: &std::io::Error) -> bool {
    let by_kind = matches!(
        err.kind(),
        std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock
    );
    #[cfg(windows)]
    {
        by_kind || err.raw_os_error() == Some(10060)
    }
    #[cfg(not(windows))]
    {
        by_kind
    }
}

fn error_chain_is_timeout(mut err: &(dyn std::error::Error + 'static)) -> bool {
    loop {
        if let Some(io_err) = err.downcast_ref::<std::io::Error>() {
            if io_error_is_timeout(io_err) {
                return true;
            }
        }
        if is_timeout(&err.to_string()) {
            return true;
        }
        let Some(next) = err.source() else {
            return false;
        };
        err = next;
    }
}

fn is_timeout(message: &str) -> bool {
    let message = message.to_lowercase();
    message.contains("timed out")
        || message.contains("timeout")
        || message.contains("did not properly respond")
        || message.contains("os error 10060")
}

fn hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

/// Percent-decode a URL component (`+` is treated as a space).
pub fn percent_decode(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut out: Vec<u8> = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b'+' => {
                out.push(b' ');
                index += 1;
            }
            b'%' if index + 2 < bytes.len() => {
                if let (Some(hi), Some(lo)) =
                    (hex_nibble(bytes[index + 1]), hex_nibble(bytes[index + 2]))
                {
                    out.push((hi << 4) | lo);
                    index += 3;
                } else {
                    out.push(b'%');
                    index += 1;
                }
            }
            byte => {
                out.push(byte);
                index += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_matches_rfc4648_vectors() {
        assert_eq!(base64_encode(b""), "");
        assert_eq!(base64_encode(b"f"), "Zg==");
        assert_eq!(base64_encode(b"fo"), "Zm8=");
        assert_eq!(base64_encode(b"foo"), "Zm9v");
        assert_eq!(base64_encode(b"ops:s3cret"), "b3BzOnMzY3JldA==");
    }

    #[test]
    fn no_proxy_domains_match_themselves_and_subdomains_only() {
        assert!(no_proxy_list_matches("example.com", "example.com", 443));
        assert!(no_proxy_list_matches("example.com", "a.example.com", 443));
        assert!(no_proxy_list_matches(".example.com", "a.example.com", 443));
        assert!(!no_proxy_list_matches("example.com", "notexample.com", 443));
        assert!(!no_proxy_list_matches(
            "example.com",
            "example.com.evil.test",
            443
        ));
        assert!(!no_proxy_list_matches("", "example.com", 443));
        assert!(no_proxy_list_matches("*", "anything.test", 1));
    }

    #[test]
    fn no_proxy_host_port_entries_only_match_that_port() {
        assert!(no_proxy_list_matches(
            "example.com:8080",
            "example.com",
            8080
        ));
        assert!(!no_proxy_list_matches(
            "example.com:8080",
            "example.com",
            443
        ));
        assert!(no_proxy_list_matches("[fd00::1]:8443", "[fd00::1]", 8443));
        assert!(!no_proxy_list_matches("[fd00::1]:8443", "[fd00::1]", 443));
    }

    #[test]
    fn no_proxy_cidr_blocks_match_addresses_inside_them() {
        assert!(no_proxy_list_matches("10.0.0.0/8", "10.1.2.3", 80));
        assert!(!no_proxy_list_matches("10.0.0.0/8", "11.0.0.1", 80));
        assert!(no_proxy_list_matches("192.168.1.0/24", "192.168.1.200", 80));
        assert!(!no_proxy_list_matches("192.168.1.0/24", "192.168.2.1", 80));
        assert!(no_proxy_list_matches("0.0.0.0/0", "8.8.8.8", 80));
        assert!(no_proxy_list_matches("fd00::/8", "[fd12::5]", 443));
        assert!(!no_proxy_list_matches("fd00::/8", "[fe80::5]", 443));
        // A CIDR never matches a hostname or the other address family.
        assert!(!no_proxy_list_matches("10.0.0.0/8", "service.internal", 80));
        assert!(!no_proxy_list_matches("fd00::/8", "10.0.0.1", 80));
        // Malformed prefixes match nothing.
        assert!(!no_proxy_list_matches("10.0.0.0/99", "10.1.2.3", 80));
    }

    #[test]
    fn no_proxy_ip_entries_match_exactly_not_as_suffixes() {
        assert!(no_proxy_list_matches("10.0.0.1", "10.0.0.1", 80));
        assert!(!no_proxy_list_matches("0.0.1", "10.0.0.1", 80));
        assert!(!no_proxy_list_matches("10.0.0.1", "110.0.0.1", 80));
    }

    #[test]
    fn percent_decoding_handles_plus_and_escapes() {
        assert_eq!(percent_decode("a+b"), "a b");
        assert_eq!(percent_decode("%2F%3D"), "/=");
        assert_eq!(percent_decode("plain"), "plain");
        assert_eq!(percent_decode("100%"), "100%");
        assert_eq!(percent_decode("%é"), "%é");
        assert_eq!(percent_decode("%aé"), "%aé");
    }

    #[test]
    fn loopback_targets_bypass_the_proxy() {
        // Regardless of the proxy environment, loopback is never proxied.
        assert!(proxy_from_env("http://127.0.0.1:8080/apps").is_none());
        assert!(proxy_from_env("http://localhost:9000/token").is_none());
    }

    #[test]
    fn no_proxy_suffix_matching_ignores_unlisted_hosts() {
        // Pure matcher: independent of the ambient NO_PROXY variable.
        assert!(!no_proxy_list_matches(
            "other.example",
            "definitely-not-listed.example",
            443
        ));
    }

    #[test]
    fn timeout_detection_matches_ureq_messages() {
        assert!(is_timeout("timed out reading response"));
        assert!(is_timeout("Operation timed out"));
        assert!(is_timeout(
            "A connection attempt failed because the connected party did not properly respond"
        ));
        assert!(is_timeout("socket failed (os error 10060)"));
        let io_err = std::io::Error::new(std::io::ErrorKind::TimedOut, "localized");
        assert!(error_chain_is_timeout(&io_err));
        assert!(!is_timeout("connection refused"));
    }

    /// Serve one canned HTTP response on an ephemeral loopback port.
    fn serve_once(response: Vec<u8>) -> String {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        std::thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                let mut request = [0u8; 4096];
                let _ = std::io::Read::read(&mut stream, &mut request);
                let _ = std::io::Write::write_all(&mut stream, &response);
            }
        });
        format!("http://{addr}/")
    }

    fn with_length(body: &[u8]) -> Vec<u8> {
        let mut out = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        )
        .into_bytes();
        out.extend_from_slice(body);
        out
    }

    fn chunked(body: &[u8]) -> Vec<u8> {
        let mut out =
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n".to_vec();
        out.extend_from_slice(format!("{:x}\r\n", body.len()).as_bytes());
        out.extend_from_slice(body);
        out.extend_from_slice(b"\r\n0\r\n\r\n");
        out
    }

    fn fetch_with_limit(response: Vec<u8>, limit: usize) -> Result<RawResponse, HttpError> {
        let url = serve_once(response);
        let mut request = Request::new("GET", &url, Duration::from_secs(5));
        request.body_limit = limit;
        request.send()
    }

    #[test]
    fn body_exactly_at_the_limit_is_returned_whole() {
        let body = vec![b'a'; 64];
        let response = fetch_with_limit(with_length(&body), 64).expect("within limit");
        assert_eq!(response.body, body);
    }

    #[test]
    fn body_one_byte_over_the_limit_is_rejected() {
        let body = vec![b'a'; 65];
        let error = fetch_with_limit(with_length(&body), 64).expect_err("over limit");
        assert!(matches!(error, HttpError::BodyTooLarge(64)));
    }

    #[test]
    fn chunked_body_without_length_is_limited_too() {
        let body = vec![b'b'; 300];
        assert!(matches!(
            fetch_with_limit(chunked(&body), 299),
            Err(HttpError::BodyTooLarge(299))
        ));
        let response = fetch_with_limit(chunked(&body), 300).expect("within limit");
        assert_eq!(response.body, body);
    }

    #[test]
    fn non_followable_3xx_bodies_are_returned_within_the_limit() {
        let body = b"{\"choices\":[1,2]}";
        let response = fetch_with_limit(
            format!(
                "HTTP/1.1 300 Multiple Choices\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            )
            .into_bytes()
            .into_iter()
            .chain(body.iter().copied())
            .collect(),
            1024,
        )
        .expect("300 is a response");
        assert_eq!(response.status, 300);
        assert_eq!(response.body, body);
    }

    #[test]
    fn oversized_non_followable_3xx_body_is_refused() {
        let body = [b'x'; 64];
        let error = fetch_with_limit(
            format!(
                "HTTP/1.1 300 Multiple Choices\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                body.len()
            )
            .into_bytes()
            .into_iter()
            .chain(body.iter().copied())
            .collect(),
            16,
        )
        .expect_err("over limit");
        assert!(matches!(error, HttpError::BodyTooLarge(16)));
    }

    #[test]
    fn only_permitted_download_urls_are_accepted() {
        assert!(is_permitted_download_url("https://api.github.com/repos/x"));
        assert!(is_permitted_download_url("http://127.0.0.1:8080/file"));
        assert!(!is_permitted_download_url(
            "http://127.0.0.1.attacker.example/file"
        ));
        assert!(!is_permitted_download_url("http://example.com/file"));
        assert!(!is_permitted_download_url("http://localhost/file"));
        assert!(!is_permitted_download_url(
            "https://user:pass@example.com/file"
        ));
        assert!(!is_permitted_download_url(
            "http://127.0.0.1@example.com/file"
        ));
        assert!(!is_permitted_download_url("ftp://example.com/file"));
        assert!(!is_permitted_download_url("not a url"));
    }
}
