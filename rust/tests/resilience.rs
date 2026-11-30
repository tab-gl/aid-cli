//! Resilience and concurrency tests: redirect policy, stale locks, crashes,
//! read-only storage and logout racing a refresh.

mod support;

use std::fs;
use std::time::{Duration, SystemTime};

use support::{command, stderr_of, stdout_of, Env, MockServer, Route};

fn me_route() -> Route {
    Route::json("GET", "/me", 200, r#"{"name":"Yash Gupta","sub":"user-1"}"#)
}

fn refresh_route(delay_ms: u64) -> Route {
    Route::json(
        "POST",
        "/token",
        200,
        r#"{"access_token":"at-2","token_type":"Bearer","expires_in":3600}"#,
    )
    .delay(Duration::from_millis(delay_ms))
}

fn lock_path(env: &Env) -> std::path::PathBuf {
    env.config_home.join("aidc").join("tokens.json.lock")
}

fn write_lock(env: &Env, contents: &str) {
    let dir = env.config_home.join("aidc");
    fs::create_dir_all(&dir).unwrap();
    fs::write(lock_path(env), contents).unwrap();
}

/* ── Redirect policy ─────────────────────────────────────────────────────── */

#[test]
fn redirect_chains_are_followed_within_the_budget() {
    use ace_id_cli::http::Request;

    let server = MockServer::start(vec![
        Route::json("GET", "/r1", 302, "").header("location", "/r2"),
        Route::json("GET", "/r2", 302, "").header("location", "/target"),
        Route::json("GET", "/target", 200, r#"{"ok":true}"#),
    ]);

    let response = Request::new(
        "GET",
        &format!("{}/r1", server.base),
        Duration::from_secs(5),
    )
    .follow_redirects(5)
    .send()
    .expect("two hops are within budget");
    assert_eq!(response.status, 200);
    assert_eq!(server.requests().len(), 3);
}

#[test]
fn redirect_budget_is_enforced() {
    use ace_id_cli::http::{HttpError, Request};

    let server = MockServer::start(vec![
        Route::json("GET", "/r1", 302, "").header("location", "/r2"),
        Route::json("GET", "/r2", 302, "").header("location", "/r3"),
        Route::json("GET", "/r3", 302, "").header("location", "/r4"),
        Route::json("GET", "/r4", 200, r#"{"ok":true}"#),
    ]);

    let result = Request::new(
        "GET",
        &format!("{}/r1", server.base),
        Duration::from_secs(5),
    )
    .follow_redirects(2)
    .send();
    match result {
        Err(HttpError::Redirect(reason)) => {
            assert!(reason.contains("more than 2 redirects"), "{reason}")
        }
        other => panic!("expected a redirect error, got {other:?}"),
    }
    // The budget stopped the chain before the final hop.
    assert!(server.requests_to("GET", "/r4").is_empty());
}

#[test]
fn credentials_are_not_forwarded_across_a_redirect() {
    use ace_id_cli::http::Request;

    let server = MockServer::start(vec![
        Route::json("GET", "/moved", 302, "").header("location", "/target"),
        Route::json("GET", "/target", 200, r#"{"ok":true}"#),
    ]);

    Request::new(
        "GET",
        &format!("{}/moved", server.base),
        Duration::from_secs(5),
    )
    .header("authorization", "Bearer should-not-leak")
    .follow_redirects(3)
    .send()
    .expect("redirect should be followed");

    let first = &server.requests_to("GET", "/moved")[0];
    assert_eq!(
        first.header("authorization"),
        Some("Bearer should-not-leak")
    );
    let second = &server.requests_to("GET", "/target")[0];
    assert_eq!(
        second.header("authorization"),
        None,
        "the redirected request must not carry the credential"
    );
}

#[test]
fn same_origin_redirect_keeps_ordinary_headers_and_drops_credentials() {
    use ace_id_cli::http::Request;

    let server = MockServer::start(vec![
        Route::json("GET", "/moved", 302, "").header("location", "/target"),
        Route::json("GET", "/target", 200, r#"{"ok":true}"#),
    ]);

    Request::new(
        "GET",
        &format!("{}/moved", server.base),
        Duration::from_secs(5),
    )
    .header("authorization", "Bearer secret")
    .header("x-api-key", "key-1")
    .header("x-trace", "trace-1")
    .follow_redirects(3)
    .send()
    .expect("same-origin redirect should be followed");

    let target = &server.requests_to("GET", "/target")[0];
    assert_eq!(target.header("authorization"), None);
    assert_eq!(target.header("x-api-key"), None);
    assert_eq!(target.header("x-trace"), Some("trace-1"));
}

#[test]
fn cross_origin_redirect_forwards_only_allowlisted_headers() {
    use ace_id_cli::http::Request;

    // A different port is a different origin.
    let other = MockServer::start(vec![Route::json("GET", "/landed", 200, r#"{"ok":true}"#)]);
    let origin =
        MockServer::start(vec![Route::json("GET", "/start", 302, "")
            .header("location", &format!("{}/landed", other.base))]);

    Request::new(
        "GET",
        &format!("{}/start", origin.base),
        Duration::from_secs(5),
    )
    .header("authorization", "Bearer secret")
    .header("cookie", "session=abc")
    .header("proxy-authorization", "Basic cHJveHk=")
    .header("x-api-key", "key-1")
    .header("x-custom-auth", "custom-credential")
    .header("accept", "application/json")
    .header("user-agent", "ace-id-cli")
    .follow_redirects(3)
    .send()
    .expect("cross-origin redirect should be followed");

    let landed = &other.requests_to("GET", "/landed")[0];
    for name in [
        "authorization",
        "cookie",
        "proxy-authorization",
        "x-api-key",
        "x-custom-auth",
    ] {
        assert_eq!(
            landed.header(name),
            None,
            "{name} must not reach another origin"
        );
    }
    assert_eq!(landed.header("accept"), Some("application/json"));
    assert_eq!(landed.header("user-agent"), Some("ace-id-cli"));
}

#[test]
fn post_redirects_301_302_303_become_a_bodyless_get() {
    use ace_id_cli::http::Request;

    let server = MockServer::start(vec![
        Route::json("POST", "/a", 301, "").header("location", "/a-target"),
        Route::json("POST", "/b", 302, "").header("location", "/b-target"),
        Route::json("POST", "/c", 303, "").header("location", "/c-target"),
        Route::json("GET", "/a-target", 200, "{}"),
        Route::json("GET", "/b-target", 200, "{}"),
        Route::json("GET", "/c-target", 200, "{}"),
    ]);

    for path in ["/a", "/b", "/c"] {
        Request::new(
            "POST",
            &format!("{}{path}", server.base),
            Duration::from_secs(5),
        )
        .form("grant_type=refresh_token".to_string())
        .follow_redirects(3)
        .send()
        .expect("redirect should be followed");
    }
    for target in ["/a-target", "/b-target", "/c-target"] {
        let hit = &server.requests_to("GET", target)[0];
        assert_eq!(hit.body, "", "{target} must not carry the body");
        assert_eq!(
            hit.header("content-type"),
            None,
            "{target} must not keep content-type"
        );
    }
}

#[test]
fn post_redirects_307_and_308_keep_method_and_body_on_the_same_origin() {
    use ace_id_cli::http::Request;

    let server = MockServer::start(vec![
        Route::json("POST", "/a", 307, "").header("location", "/a-target"),
        Route::json("POST", "/a-target", 200, "{}"),
        Route::json("POST", "/b", 308, "").header("location", "/b-target"),
        Route::json("POST", "/b-target", 200, "{}"),
    ]);

    for path in ["/a", "/b"] {
        Request::new(
            "POST",
            &format!("{}{path}", server.base),
            Duration::from_secs(5),
        )
        .form("grant_type=refresh_token".to_string())
        .follow_redirects(3)
        .send()
        .expect("redirect should be followed");
    }
    for target in ["/a-target", "/b-target"] {
        let hit = &server.requests_to("POST", target)[0];
        assert_eq!(
            hit.body, "grant_type=refresh_token",
            "{target} must resend the body"
        );
        assert_eq!(
            hit.header("content-type"),
            Some("application/x-www-form-urlencoded")
        );
    }
}

#[test]
fn a_307_body_is_never_resent_to_another_origin() {
    use ace_id_cli::http::{HttpError, Request};

    let other = MockServer::start(vec![Route::json("POST", "/landed", 200, "{}")]);
    let origin = MockServer::start(vec![Route::json("POST", "/start", 307, "")
        .header("location", &format!("{}/landed", other.base))]);

    let result = Request::new(
        "POST",
        &format!("{}/start", origin.base),
        Duration::from_secs(5),
    )
    .form("refresh_token=rt-1".to_string())
    .follow_redirects(3)
    .send();
    assert!(
        matches!(result, Err(HttpError::Redirect(ref reason)) if reason.contains("different origin")),
        "got {result:?}"
    );
    assert!(
        other.requests().is_empty(),
        "the body must not reach another origin"
    );
}

#[test]
fn redirect_loops_stop_at_the_budget() {
    use ace_id_cli::http::{HttpError, Request};

    let server = MockServer::start(vec![
        Route::json("GET", "/loop", 302, "").header("location", "/loop")
    ]);

    let result = Request::new(
        "GET",
        &format!("{}/loop", server.base),
        Duration::from_secs(5),
    )
    .follow_redirects(3)
    .send();
    assert!(
        matches!(result, Err(HttpError::Redirect(ref reason)) if reason.contains("more than 3 redirects")),
        "got {result:?}"
    );
    // The initial request plus exactly three followed hops.
    assert_eq!(server.requests_to("GET", "/loop").len(), 4);
}

#[test]
fn redirect_without_location_is_an_error() {
    use ace_id_cli::http::{HttpError, Request};

    let server = MockServer::start(vec![Route::json("GET", "/nowhere", 302, "")]);

    let result = Request::new(
        "GET",
        &format!("{}/nowhere", server.base),
        Duration::from_secs(5),
    )
    .follow_redirects(3)
    .send();
    assert!(
        matches!(result, Err(HttpError::Redirect(ref reason)) if reason.contains("without a location")),
        "got {result:?}"
    );
}

#[test]
fn redirect_to_a_url_with_embedded_credentials_is_refused() {
    use ace_id_cli::http::{HttpError, Request};

    let server = MockServer::start(vec![Route::json("GET", "/start", 302, "")
        .header("location", "http://user:pass@127.0.0.1:1/target")]);

    let result = Request::new(
        "GET",
        &format!("{}/start", server.base),
        Duration::from_secs(5),
    )
    .follow_redirects(3)
    .send();
    assert!(
        matches!(result, Err(HttpError::Redirect(_))),
        "got {result:?}"
    );
    assert_eq!(server.requests().len(), 1, "no hop may be attempted");
}

#[test]
fn non_redirect_3xx_responses_are_returned_not_followed() {
    use ace_id_cli::http::Request;

    let server = MockServer::start(vec![
        Route::json("GET", "/not-modified", 304, ""),
        Route::json("GET", "/multi", 300, "").header("location", "/target"),
        Route::json("GET", "/target", 200, "{}"),
    ]);

    let not_modified = Request::new(
        "GET",
        &format!("{}/not-modified", server.base),
        Duration::from_secs(5),
    )
    .follow_redirects(3)
    .send()
    .expect("304 is a response, not a redirect");
    assert_eq!(not_modified.status, 304);

    let multi = Request::new(
        "GET",
        &format!("{}/multi", server.base),
        Duration::from_secs(5),
    )
    .follow_redirects(3)
    .send()
    .expect("300 is returned to the caller");
    assert_eq!(multi.status, 300);
    assert!(server.requests_to("GET", "/target").is_empty());
}

#[test]
fn redirects_to_untrusted_plain_http_hosts_are_refused() {
    use ace_id_cli::http::redirect_target;

    assert!(redirect_target("http://127.0.0.1:9/a", "http://example.com/b").is_err());
    assert!(redirect_target("https://api.example.com/a", "http://api.example.com/b").is_err());
    assert!(redirect_target("https://api.example.com/a", "https://cdn.example.net/b").is_ok());
}

#[test]
fn stale_entity_headers_are_removed_with_the_body() {
    use ace_id_cli::http::Request;

    let server = MockServer::start(vec![
        Route::json("POST", "/a", 302, "").header("location", "/a-target"),
        Route::json("GET", "/a-target", 200, "{}"),
        Route::json("GET", "/plain", 302, "").header("location", "/plain-target"),
        Route::json("GET", "/plain-target", 200, "{}"),
    ]);

    // A caller-supplied content-length on a bodyless GET would make the server
    // wait for bytes that never come, so it must not reach the wire.
    Request::new(
        "GET",
        &format!("{}/plain", server.base),
        Duration::from_secs(5),
    )
    .header("content-length", "99")
    .header("content-encoding", "gzip")
    .follow_redirects(3)
    .send()
    .expect("bodyless GET should complete");
    let plain = &server.requests_to("GET", "/plain-target")[0];
    assert_eq!(plain.header("content-length"), None);
    assert_eq!(plain.header("content-encoding"), None);

    // POST converted to GET keeps no entity headers from the original request.
    Request::new(
        "POST",
        &format!("{}/a", server.base),
        Duration::from_secs(5),
    )
    .form("grant_type=refresh_token".to_string())
    .header("content-encoding", "gzip")
    .follow_redirects(3)
    .send()
    .expect("redirect should be followed");
    let converted = &server.requests_to("GET", "/a-target")[0];
    assert_eq!(converted.header("content-type"), None);
    assert_eq!(converted.header("content-encoding"), None);
    assert_eq!(converted.body, "");
}

#[test]
fn a_300_response_body_reaches_the_caller() {
    use ace_id_cli::http::Request;

    let server = MockServer::start(vec![Route::json(
        "GET",
        "/choices",
        300,
        r#"{"choices":["a","b"]}"#,
    )
    .header("location", "/target")]);

    let response = Request::new(
        "GET",
        &format!("{}/choices", server.base),
        Duration::from_secs(5),
    )
    .follow_redirects(3)
    .send()
    .expect("300 is returned, not followed");
    assert_eq!(response.status, 300);
    assert_eq!(
        String::from_utf8_lossy(&response.body),
        r#"{"choices":["a","b"]}"#
    );
    assert!(server.requests_to("GET", "/target").is_empty());
}

/* ── Lock recovery and crashes ───────────────────────────────────────────── */

#[test]
fn a_lock_left_by_a_dead_process_is_recovered() {
    // `logout` always takes the session lock, so it exercises stale-lock recovery.
    let env = Env::new("lock-dead-pid");
    env.seed_tokens("at-1", 3_600_000, None);
    // A pid that cannot be running: 2^31-1 is above the default pid_max.
    write_lock(&env, r#"{"pid":2147483647,"created_at":0}"#);

    let output = env.run(&["logout"], &[]);
    assert!(output.status.success(), "{}", stderr_of(&output));
    assert!(!lock_path(&env).exists(), "the stale lock must be removed");
    assert!(!env.tokens_path().exists());
}

#[test]
fn an_ancient_lock_without_a_pid_is_recovered() {
    let env = Env::new("lock-no-pid");
    env.seed_tokens("at-1", 3_600_000, None);
    write_lock(&env, "not json at all");

    let handle = fs::File::options()
        .write(true)
        .open(lock_path(&env))
        .unwrap();
    let old = SystemTime::now() - Duration::from_secs(120);
    handle
        .set_times(fs::FileTimes::new().set_modified(old))
        .unwrap();
    drop(handle);

    let output = env.run(&["logout"], &[]);
    assert!(output.status.success(), "{}", stderr_of(&output));
    assert!(!lock_path(&env).exists());
}

#[test]
fn logout_during_a_refresh_leaves_no_session() {
    // A refresh is in flight (the token endpoint is slow) while `logout` runs.
    // Whatever the interleaving, the session must end up deleted.
    let server = MockServer::start(vec![me_route(), refresh_route(400)]);
    let env = Env::new("logout-race");
    env.seed_tokens("at-1", -1_000, Some("rt-1"));

    let refreshing = command(&env.dir, &env.config_home, &[("AIDC_ISSUER", &server.base)])
        .arg("whoami")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .expect("spawn whoami");

    std::thread::sleep(Duration::from_millis(120));

    let logout = env.run(&["logout"], &[("AIDC_ISSUER", &server.base)]);
    let refresh = refreshing.wait_with_output().expect("whoami output");

    assert!(
        logout.status.success(),
        "logout must succeed: {}",
        stderr_of(&logout)
    );
    assert!(
        !env.tokens_path().exists(),
        "no session may survive a logout (whoami exit={:?}, stderr={})",
        refresh.status.code(),
        stderr_of(&refresh)
    );
    assert!(!lock_path(&env).exists(), "no lock file may be left behind");
}

/* ── Storage failures ────────────────────────────────────────────────────── */

#[cfg(unix)]
#[test]
fn a_widened_config_directory_is_repaired() {
    use std::os::unix::fs::PermissionsExt;

    // v1 chmods the token directory to 0700 on every access; v2 does the same, so
    // a directory someone widened is tightened again rather than used as-is.
    let server = MockServer::start(vec![me_route()]);
    let env = Env::new("dir-mode");
    env.seed_tokens("at-1", 3_600_000, None);

    let dir = env.config_home.join("aidc");
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o777)).unwrap();

    let output = env.run(&["whoami"], &[("AIDC_ISSUER", &server.base)]);
    assert!(output.status.success(), "{}", stderr_of(&output));
    let mode = fs::metadata(&dir).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o700, "the directory must be tightened");
}

#[test]
fn unwritable_storage_is_reported_without_panicking() {
    // A true ENOSPC cannot be produced without a tiny filesystem, so the storage
    // path is made unusable instead: `aidc` exists as a regular file, so neither
    // the lock nor the token file can be created.
    let env = Env::new("unwritable");
    let blocking = env.config_home.join("aidc");
    fs::write(&blocking, "not a directory").unwrap();

    let output = env.run(&["logout"], &[]);
    assert_eq!(output.status.code(), Some(1), "{:?}", stdout_of(&output));
    let stderr = stderr_of(&output);
    assert!(
        stderr.contains("Could not create the configuration directory")
            || stderr.contains("Could not write")
            || stderr.contains("Not a directory"),
        "expected a clean storage error, got: {stderr}"
    );
    assert!(
        !stderr.contains("panicked"),
        "the CLI must not panic on storage failures"
    );

    // The blocking file is untouched: nothing was written through it.
    assert_eq!(fs::read_to_string(&blocking).unwrap(), "not a directory");
}

/* ── Proxy behaviour ─────────────────────────────────────────────────────── */

/// Serialises the two tests that mutate process-wide proxy variables.
static PROXY_ENV_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// A recorded proxy request: request line plus lower-cased headers.
type ProxyRequest = (String, Vec<(String, String)>);
type ProxyLog = std::sync::Arc<std::sync::Mutex<Vec<ProxyRequest>>>;

fn proxy_server(require_auth: bool) -> (String, ProxyLog) {
    use std::io::{Read, Write};
    use std::net::TcpListener;

    let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind proxy");
    let port = listener.local_addr().unwrap().port();
    let seen: ProxyLog = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let seen_thread = std::sync::Arc::clone(&seen);

    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { break };
            let mut buffer = Vec::new();
            let mut chunk = [0u8; 1024];
            while let Ok(read) = stream.read(&mut chunk) {
                if read == 0 {
                    break;
                }
                buffer.extend_from_slice(&chunk[..read]);
                if buffer.windows(4).any(|w| w == b"\r\n\r\n") {
                    break;
                }
            }
            let head = String::from_utf8_lossy(&buffer).to_string();
            let mut lines = head.lines();
            let request_line = lines.next().unwrap_or("").to_string();
            let headers: Vec<(String, String)> = lines
                .filter_map(|line| line.split_once(':'))
                .map(|(name, value)| (name.trim().to_lowercase(), value.trim().to_string()))
                .collect();
            seen_thread
                .lock()
                .unwrap()
                .push((request_line.clone(), headers.clone()));

            let authorized = headers.iter().any(|(name, value)| {
                name == "proxy-authorization" && value == "Basic dXNlcjpwYXNz"
            });
            let body = r#"{"proxied":true}"#;
            let (status, payload) = if require_auth && !authorized {
                (
                    "407 Proxy Authentication Required",
                    r#"{"message":"auth required"}"#,
                )
            } else {
                ("200 OK", body)
            };
            let challenge = if status.starts_with("407") {
                "proxy-authenticate: Basic realm=\"ace-id-test\"\r\n"
            } else {
                ""
            };
            let response = format!(
                "HTTP/1.1 {status}\r\ncontent-type: application/json\r\n{challenge}content-length: {}\r\nconnection: close\r\n\r\n{payload}",
                payload.len()
            );
            let _ = stream.write_all(response.as_bytes());
            let _ = stream.flush();
        }
    });

    (format!("http://127.0.0.1:{port}"), seen)
}

#[test]
fn authenticated_proxies_are_reported_not_silently_ignored() {
    // ureq 2.x does not retry after a 407, so a proxy that demands auth must
    // fail loudly instead of appearing to work. Credentials from the proxy URL
    // are sent to that proxy on plain-HTTP requests, never invented, and never
    // leaked into the error text.
    use ace_id_cli::http::Request;

    let _guard = PROXY_ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let (proxy, seen) = proxy_server(true);
    let authority = proxy.trim_start_matches("http://").to_string();
    std::env::remove_var("HTTPS_PROXY");
    std::env::remove_var("NO_PROXY");
    std::env::remove_var("no_proxy");

    // 1. No credentials configured: the 407 surfaces, with no retry and no header.
    std::env::set_var("HTTP_PROXY", format!("http://{authority}"));
    let response = Request::new("GET", "http://192.0.2.1/me", Duration::from_secs(5))
        .send()
        .expect("a 407 is a response, not a transport failure");
    assert_eq!(
        response.status, 407,
        "an auth-required proxy must surface as 407"
    );
    {
        let requests = seen.lock().unwrap().clone();
        assert_eq!(requests.len(), 1, "no retry is attempted: {requests:?}");
        assert!(
            !requests[0]
                .1
                .iter()
                .any(|(name, _)| name == "proxy-authorization"),
            "proxy credentials must not be invented: {requests:?}"
        );
    }

    // 2. Credentials in the proxy URL: they go to the proxy, and the request succeeds.
    std::env::set_var("HTTP_PROXY", format!("http://user:pass@{authority}"));
    let response = Request::new("GET", "http://192.0.2.1/me", Duration::from_secs(5))
        .send()
        .expect("authorised proxied request");
    assert_eq!(response.status, 200);
    let requests = seen.lock().unwrap().clone();
    assert_eq!(requests.len(), 2, "{requests:?}");
    assert_eq!(
        requests[1]
            .1
            .iter()
            .find(|(name, _)| name == "proxy-authorization")
            .map(|(_, value)| value.as_str()),
        Some("Basic dXNlcjpwYXNz"),
    );

    std::env::remove_var("HTTP_PROXY");
}

#[test]
fn no_proxy_excludes_hosts_from_proxy_selection() {
    // Selection is decided before any socket is opened, so this needs no network:
    // an excluded host must resolve to "no proxy", everything else to the proxy.
    let _guard = PROXY_ENV_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    std::env::set_var("HTTP_PROXY", "http://127.0.0.1:3128");
    std::env::remove_var("HTTPS_PROXY");
    std::env::remove_var("no_proxy");

    for (no_proxy, url, expected) in [
        ("blocked.invalid", "http://blocked.invalid/me", false),
        ("blocked.invalid", "http://api.blocked.invalid/me", false),
        (".blocked.invalid", "http://api.blocked.invalid/me", false),
        ("*", "http://anything.invalid/me", false),
        ("other.invalid", "http://blocked.invalid/me", true),
        ("", "http://blocked.invalid/me", true),
        // Loopback is never proxied, whatever NO_PROXY says.
        ("", "http://127.0.0.1:9000/me", false),
    ] {
        std::env::set_var("NO_PROXY", no_proxy);
        let selected = ace_id_cli::http::proxy_from_env(url).is_some();
        assert_eq!(
            selected,
            expected,
            "NO_PROXY={no_proxy:?} url={url} should{} use the proxy",
            if expected { "" } else { " not" }
        );
    }

    std::env::remove_var("HTTP_PROXY");
    std::env::remove_var("NO_PROXY");
}
