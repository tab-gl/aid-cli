//! Browser callback handling for `aid login`: the callback deadline is absolute,
//! and malformed or unauthorised callbacks fail without leaking credentials.

mod support;

use std::io::{BufRead, BufReader, Write};
use std::net::TcpStream;
use std::process::{Child, Output, Stdio};
use std::time::{Duration, Instant};

use support::{command, free_port, stderr_of, Env, MockServer, Route};

fn token_route() -> Route {
    Route::json(
        "POST",
        "/token",
        200,
        r#"{"access_token":"at-1","token_type":"Bearer","expires_in":3600}"#,
    )
}

/// Spawn `aid login` with a short callback deadline and return it with its
/// callback port and the `state` value from the authorize URL.
fn start_login(env: &Env, server: &MockServer, callback_ms: u64) -> (Child, u16, String) {
    let port = free_port();
    let mut child = command(
        &env.dir,
        &env.config_home,
        &[
            ("AIDC_ISSUER", &server.base),
            ("AIDC_PORT", &port.to_string()),
            ("AIDC_CALLBACK_TIMEOUT_MS", &callback_ms.to_string()),
        ],
    )
    .arg("login")
    .stdout(Stdio::piped())
    .stderr(Stdio::piped())
    .spawn()
    .expect("spawn login");

    let mut reader = BufReader::new(child.stdout.take().expect("stdout"));
    let mut line = String::new();
    let mut state = None;
    while reader.read_line(&mut line).expect("read") > 0 {
        if let Some(url) = line.split_whitespace().find(|word| word.contains("/auth?")) {
            let parsed = url::Url::parse(url).expect("authorize url");
            state = parsed
                .query_pairs()
                .find(|(key, _)| key == "state")
                .map(|(_, value)| value.into_owned());
            break;
        }
        line.clear();
    }
    let state = state.expect("authorize URL with state");
    // Keep draining stdout: dropping the reader would break the pipe and make
    // the CLI fail on its next print, which is not what these tests exercise.
    std::thread::spawn(move || {
        let _ = std::io::copy(&mut reader, &mut std::io::sink());
    });
    (child, port, state)
}

fn wait_with_limit(mut child: Child, limit: Duration) -> Output {
    let started = Instant::now();
    loop {
        if child.try_wait().expect("try_wait").is_some() {
            return child.wait_with_output().expect("output");
        }
        if started.elapsed() > limit {
            let _ = child.kill();
            panic!("login did not finish within {limit:?}");
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

fn get(port: u16, target: &str) {
    if let Ok(mut stream) = TcpStream::connect(("127.0.0.1", port)) {
        let request =
            format!("GET {target} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
        let _ = stream.write_all(request.as_bytes());
        let mut sink = Vec::new();
        let _ = std::io::Read::read_to_end(&mut stream, &mut sink);
    }
}

#[test]
fn callback_deadline_is_absolute_even_for_a_trickling_client() {
    let server = MockServer::start(vec![token_route()]);
    let env = Env::new("oauth-trickle");
    let (child, port, _state) = start_login(&env, &server, 1_500);

    // Send one byte every 200 ms and never finish the request head. The old
    // per-read timeout let this hold the login for minutes.
    let trickle = std::thread::spawn(move || {
        let Ok(mut stream) = TcpStream::connect(("127.0.0.1", port)) else {
            return;
        };
        let _ = stream.write_all(b"GET /callback?");
        for _ in 0..500 {
            std::thread::sleep(Duration::from_millis(200));
            if stream.write_all(b"a").is_err() {
                return;
            }
        }
    });

    let started = Instant::now();
    let output = wait_with_limit(child, Duration::from_secs(10));
    assert!(!output.status.success());
    assert!(
        stderr_of(&output).contains("Timed out"),
        "{}",
        stderr_of(&output)
    );
    assert!(started.elapsed() < Duration::from_secs(8));
    let _ = trickle.join();
}

#[test]
fn malformed_and_unauthorised_callbacks_fail_cleanly() {
    let server = MockServer::start(vec![token_route()]);

    // Provider error with the correct state: login fails, no tokens stored.
    let env = Env::new("oauth-error");
    let (child, port, state) = start_login(&env, &server, 5_000);
    get(
        port,
        &format!("/callback?state={state}&error=access_denied"),
    );
    let output = wait_with_limit(child, Duration::from_secs(10));
    assert!(!output.status.success());
    assert!(
        stderr_of(&output).contains("rejected"),
        "{}",
        stderr_of(&output)
    );
    assert!(!env.tokens_path().exists());

    // Correct state but no code: login fails with a clear message.
    let env = Env::new("oauth-nocode");
    let (child, port, state) = start_login(&env, &server, 5_000);
    get(port, &format!("/callback?state={state}"));
    let output = wait_with_limit(child, Duration::from_secs(10));
    assert!(!output.status.success());
    assert!(stderr_of(&output).contains("No authorization code"));

    // Bad state, empty code and a wrong path are ignored; the real callback wins.
    let env = Env::new("oauth-forged");
    let (child, port, state) = start_login(&env, &server, 5_000);
    get(port, "/callback?state=forged&code=stolen");
    get(port, "/other?state=x");
    get(port, &format!("/callback?state={state}&code=real-code"));
    let output = wait_with_limit(child, Duration::from_secs(10));
    assert!(
        output.status.success(),
        "stdout: {} stderr: {}",
        support::stdout_of(&output),
        stderr_of(&output)
    );
    let body = server.requests_to("POST", "/token");
    assert_eq!(body.len(), 1);
    assert!(body[0].body.contains("code=real-code"));
}

#[test]
fn slow_client_cannot_starve_real_callback_and_response_sets_security_headers() {
    use std::io::Read;

    let server = MockServer::start(vec![token_route()]);
    let env = Env::new("oauth-concurrent");
    let (child, port, state) = start_login(&env, &server, 5_000);

    // Hold one incomplete socket open while sending the valid callback on a second socket.
    let mut stalled = TcpStream::connect(("127.0.0.1", port)).unwrap();
    stalled.write_all(b"GET /callback?").unwrap();

    let mut real = TcpStream::connect(("127.0.0.1", port)).unwrap();
    let req = format!(
        "GET /callback?state={state}&code=winner HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
    );
    real.write_all(req.as_bytes()).unwrap();
    let mut response = String::new();
    let _ = real.read_to_string(&mut response);
    let lower = response.to_ascii_lowercase();
    assert!(lower.contains("content-security-policy:"), "{response}");
    assert!(lower.contains("referrer-policy: no-referrer"), "{response}");

    let output = wait_with_limit(child, Duration::from_secs(10));
    drop(stalled);
    assert!(
        output.status.success(),
        "stdout: {} stderr: {}",
        support::stdout_of(&output),
        stderr_of(&output)
    );
}
