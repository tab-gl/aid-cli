//! End-to-end proxy behaviour. Environment variables are process-wide, so every
//! check lives in one test function to avoid races with parallel tests.

mod support;

use std::time::Duration;

use ace_id_cli::http::{HttpError, Request};
use support::{MockServer, Route};

const TIMEOUT: Duration = Duration::from_secs(5);

fn clear_proxy_env() {
    for name in [
        "HTTP_PROXY",
        "http_proxy",
        "HTTPS_PROXY",
        "https_proxy",
        "NO_PROXY",
        "no_proxy",
    ] {
        std::env::remove_var(name);
    }
}

#[test]
fn proxy_routing_credentials_and_failure_modes() {
    clear_proxy_env();
    let upstream = "http://upstream.invalid/me";

    // 1. A plain-HTTP request is sent to the proxy in absolute form with
    //    Basic proxy credentials, and the proxy's answer is returned.
    let proxy = MockServer::start(vec![Route::json("GET", upstream, 200, r#"{"ok":true}"#)]);
    let authority = proxy.base.trim_start_matches("http://");
    std::env::set_var("HTTP_PROXY", format!("http://ops:s3cret@{authority}"));

    let response = Request::new("GET", upstream, TIMEOUT)
        .send()
        .expect("request through the proxy");
    assert_eq!(response.status, 200);
    let seen = proxy.requests();
    assert_eq!(seen.len(), 1);
    assert_eq!(
        seen[0].target, upstream,
        "proxy must receive the absolute URL"
    );
    assert_eq!(
        seen[0].header("proxy-authorization"),
        Some("Basic b3BzOnMzY3JldA==")
    );

    // 2. An unreachable proxy fails, and the error never echoes its credentials.
    let dead = std::net::TcpListener::bind("127.0.0.1:0")
        .and_then(|listener| listener.local_addr())
        .expect("reserve a port");
    std::env::set_var("HTTP_PROXY", format!("http://ops:s3cret@{dead}"));
    let err = Request::new("GET", upstream, TIMEOUT)
        .send()
        .expect_err("dead proxy must fail");
    let rendered = format!("{err:?}");
    assert!(
        !rendered.contains("s3cret"),
        "credentials leaked: {rendered}"
    );
    assert!(matches!(err, HttpError::Transport(_) | HttpError::Timeout));

    // 3. A malformed proxy URL is an error. It must not fall back to a direct
    //    connection, which would bypass the proxy the user configured.
    std::env::set_var("HTTP_PROXY", "http://[not-a-host");
    let err = Request::new("GET", upstream, TIMEOUT)
        .send()
        .expect_err("malformed proxy must fail");
    match err {
        HttpError::Transport(message) => {
            assert!(
                message.contains("proxy URL in HTTPS_PROXY/HTTP_PROXY is invalid"),
                "{message}"
            );
            assert!(!message.contains("not-a-host"), "{message}");
        }
        other => panic!("expected a transport error, got {other:?}"),
    }

    // 4. NO_PROXY bypasses the proxy for a listed host.
    std::env::set_var("HTTP_PROXY", format!("http://{authority}"));
    std::env::set_var("NO_PROXY", "upstream.invalid:80");
    assert!(ace_id_cli::http::proxy_from_env(upstream).is_none());
    assert!(ace_id_cli::http::proxy_from_env("http://upstream.invalid:81/x").is_some());

    clear_proxy_env();
}
