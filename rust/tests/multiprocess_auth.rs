//! Multiprocess authentication stress tests. Each test runs real `aid` processes
//! against the same config directory, which is how the session lock is exercised
//! in the field. Nothing here needs a fault hook.

mod support;

use std::fs;
use std::process::{Child, Stdio};
use std::time::{Duration, Instant};

use support::{command, stderr_of, Env, MockServer, Route};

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

fn spawn(env: &Env, issuer: &str, args: &[&str]) -> Child {
    command(&env.dir, &env.config_home, &[("AIDC_ISSUER", issuer)])
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn aid")
}

/// The token file must always parse as a complete session.
fn assert_session_intact(env: &Env) {
    let raw = fs::read_to_string(env.tokens_path()).expect("token file must exist");
    let value: serde_json::Value =
        serde_json::from_str(&raw).expect("token file must never be partially written");
    assert!(value.get("access_token").and_then(|v| v.as_str()).is_some());
}

#[test]
fn simultaneous_refreshes_keep_a_valid_session() {
    let server = MockServer::start(vec![me_route(), refresh_route(150)]);
    let env = Env::new("mp-refresh");
    env.seed_tokens("at-1", -1_000, Some("rt-1"));

    let children: Vec<Child> = (0..6)
        .map(|_| spawn(&env, &server.base, &["whoami"]))
        .collect();
    for child in children {
        let output = child.wait_with_output().expect("wait");
        assert!(output.status.success(), "{}", stderr_of(&output));
    }

    assert_session_intact(&env);
    assert!(!lock_path(&env).exists(), "no lock may be left behind");
    // Each process re-reads the session under the lock, so only the first one
    // to get there should need to refresh.
    assert_eq!(server.requests_to("POST", "/token").len(), 1);
}

#[test]
fn logout_racing_refreshes_always_ends_signed_out() {
    // Repeat the race: the interleaving changes from run to run.
    for round in 0..8 {
        let server = MockServer::start(vec![me_route(), refresh_route(60)]);
        let env = Env::new(&format!("mp-logout-{round}"));
        env.seed_tokens("at-1", -1_000, Some("rt-1"));

        let refreshers: Vec<Child> = (0..3)
            .map(|_| spawn(&env, &server.base, &["whoami"]))
            .collect();
        std::thread::sleep(Duration::from_millis(20 * round));
        let logout = spawn(&env, &server.base, &["logout"]);

        let logout = logout.wait_with_output().expect("logout");
        assert!(logout.status.success(), "{}", stderr_of(&logout));
        for child in refreshers {
            let _ = child.wait_with_output();
        }
        assert!(
            !env.tokens_path().exists(),
            "round {round}: a refresh that finished after logout must not restore the session"
        );
        assert!(!lock_path(&env).exists(), "round {round}: lock left behind");
    }
}

#[test]
fn concurrent_stale_lock_recovery_never_hangs_or_fails() {
    let env = Env::new("mp-stale");
    env.seed_tokens("at-1", 3_600_000, None);
    let dir = env.config_home.join("aidc");
    fs::create_dir_all(&dir).unwrap();
    // A dead owner: 2^31-1 cannot be a running pid.
    fs::write(lock_path(&env), r#"{"pid":2147483647,"created_at":0}"#).unwrap();

    let started = Instant::now();
    let children: Vec<Child> = (0..6)
        .map(|_| spawn(&env, "http://127.0.0.1:1", &["logout"]))
        .collect();
    for child in children {
        let output = child.wait_with_output().expect("wait");
        assert!(output.status.success(), "{}", stderr_of(&output));
    }
    // Recovery must not burn the whole 30-second wait budget.
    assert!(started.elapsed() < Duration::from_secs(25));
    assert!(!lock_path(&env).exists());
    assert!(!env.tokens_path().exists());
}

#[test]
fn a_killed_lock_holder_does_not_block_the_next_process() {
    // The holder is stuck in a slow refresh while holding the session lock. It is
    // killed and reaped; the next process must recover the lock promptly.
    let server = MockServer::start(vec![me_route(), refresh_route(5_000)]);
    let env = Env::new("mp-killed");
    env.seed_tokens("at-1", -1_000, Some("rt-1"));

    let mut holder = spawn(&env, &server.base, &["whoami"]);
    let deadline = Instant::now() + Duration::from_secs(5);
    while !lock_path(&env).exists() {
        assert!(Instant::now() < deadline, "holder never took the lock");
        std::thread::sleep(Duration::from_millis(10));
    }
    holder.kill().expect("kill holder");
    // Reap it: an unreaped zombie still has a /proc entry and would look alive.
    let _ = holder.wait();

    let started = Instant::now();
    let output = spawn(&env, &server.base, &["logout"])
        .wait_with_output()
        .expect("logout");
    assert!(output.status.success(), "{}", stderr_of(&output));
    assert!(started.elapsed() < Duration::from_secs(10));
    assert!(!lock_path(&env).exists());
}

#[test]
fn refresh_failure_keeps_the_previous_session() {
    let server = MockServer::start(vec![
        me_route(),
        Route::json("POST", "/token", 500, r#"{"error":"server_error"}"#),
    ]);
    let env = Env::new("mp-refresh-fail");
    env.seed_tokens("at-1", -1_000, Some("rt-1"));
    let before = fs::read_to_string(env.tokens_path()).unwrap();

    let output = spawn(&env, &server.base, &["whoami"])
        .wait_with_output()
        .expect("whoami");
    assert!(!output.status.success());
    assert_eq!(
        fs::read_to_string(env.tokens_path()).unwrap(),
        before,
        "a failed refresh must not destroy the stored session"
    );
}

#[test]
fn unreachable_issuer_keeps_the_previous_session() {
    let env = Env::new("mp-offline");
    env.seed_tokens("at-1", -1_000, Some("rt-1"));
    let before = fs::read_to_string(env.tokens_path()).unwrap();

    let output = spawn(&env, "http://127.0.0.1:1", &["whoami"])
        .wait_with_output()
        .expect("whoami");
    assert!(!output.status.success());
    assert_eq!(fs::read_to_string(env.tokens_path()).unwrap(), before);
}

#[test]
fn a_truncated_token_file_is_reported_not_silently_discarded() {
    let env = Env::new("mp-truncated");
    let dir = env.config_home.join("aidc");
    fs::create_dir_all(&dir).unwrap();
    fs::write(env.tokens_path(), r#"{"access_token":"at-1","expi"#).unwrap();

    let output = spawn(&env, "http://127.0.0.1:1", &["whoami"])
        .wait_with_output()
        .expect("whoami");
    assert!(!output.status.success());
    assert!(stderr_of(&output).contains("invalid") || stderr_of(&output).contains("unsafe"));
    assert!(
        env.tokens_path().exists(),
        "the file is left for the user to inspect"
    );
}
