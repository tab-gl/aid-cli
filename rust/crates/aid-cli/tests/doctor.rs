//! Integration tests for `aid doctor` (schema, read-only guarantee, secret
//! redaction, offline mode, category filters, network probes, and `--fix`).

mod support;

use serde_json::Value;
use support::{stderr_of, stdout_of, Env, MockServer, Route};

#[test]
fn doctor_offline_json_emits_schema_v1_and_is_strictly_read_only() {
    let env = Env::new("doctor-readonly");
    let aidc_dir = env.config_home.join("aidc");
    assert!(!aidc_dir.exists());

    let output = env.run(&["doctor", "--offline", "--json"], &[]);
    assert!(
        output.status.success(),
        "stdout: {}\nstderr: {}",
        stdout_of(&output),
        stderr_of(&output)
    );
    assert!(
        stderr_of(&output).trim().is_empty(),
        "doctor --json should not pollute stderr"
    );
    assert!(
        !aidc_dir.exists(),
        "doctor without --fix must never create the config directory"
    );

    let report: Value = serde_json::from_str(&stdout_of(&output)).expect("valid json");
    assert_eq!(report["schema_version"], 1);
    assert_eq!(report["offline"], true);
    assert_eq!(report["categories"].as_array().unwrap().len(), 9);
    assert!(report["repairs"].as_array().unwrap().is_empty());

    let checks = report["checks"].as_array().unwrap();
    assert!(!checks.is_empty());
    let summary = &report["summary"];
    assert_eq!(summary["total"], checks.len() as u64);
    assert_eq!(summary["failed"], 0);

    // Network and update availability checks must be skipped offline.
    for id in [
        "network.issuer_reachability",
        "network.api_session",
        "updates.availability",
    ] {
        let item = checks.iter().find(|c| c["id"] == id).expect(id);
        assert_eq!(item["status"], "skipped", "{id} must be skipped offline");
    }
}

#[test]
fn doctor_never_leaks_tokens_or_proxy_credentials_even_in_verbose_json() {
    let env = Env::new("doctor-secrets");
    let secret_access = "eyJ_SUPER_SECRET_ACCESS_TOKEN_12345";
    let secret_refresh = "ref_SUPER_SECRET_REFRESH_TOKEN_67890";
    let secret_proxy_pw = "Pr0xyP@ssW0rd_999";
    let secret_env = "AIDC_TEST_SECRET_VALUE_4242";
    env.seed_tokens(secret_access, 3_600_000, Some(secret_refresh));

    let proxy = format!("http://alice:{secret_proxy_pw}@proxy.example.com:8080");
    let output = env.run(
        &["doctor", "--offline", "--verbose", "--json"],
        &[("HTTPS_PROXY", &proxy), ("AIDC_CUSTOM_SECRET", secret_env)],
    );
    let combined = format!("{}\n{}", stdout_of(&output), stderr_of(&output));
    for forbidden in [secret_access, secret_refresh, secret_proxy_pw, secret_env] {
        assert!(
            !combined.contains(forbidden),
            "doctor leaked secret `{forbidden}` in output"
        );
    }
    assert!(
        combined.contains("[REDACTED]"),
        "expected redacted placeholder in verbose output"
    );
}

#[test]
fn doctor_check_filter_and_unknown_category() {
    let env = Env::new("doctor-filter");
    let output = env.run(
        &["doctor", "--offline", "--json", "--check", "auth,project"],
        &[],
    );
    assert!(output.status.success());
    let report: Value = serde_json::from_str(&stdout_of(&output)).unwrap();
    let cats: Vec<&str> = report["categories"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(Value::as_str)
        .collect();
    assert_eq!(cats, vec!["auth", "project"]);

    let bad = env.run(&["doctor", "--check", "nonexistent"], &[]);
    assert!(!bad.status.success());
    assert!(stderr_of(&bad).contains("Unknown doctor category: nonexistent"));
}

#[test]
fn doctor_exits_nonzero_on_errors_without_extra_failure_line_and_leaves_files_intact() {
    let env = Env::new("doctor-fail");
    env.write(".aid.json", "{ broken json");
    let output = env.run(
        &["doctor", "--offline", "--json", "--check", "project"],
        &[],
    );
    assert_eq!(output.status.code(), Some(1));
    assert!(stderr_of(&output).trim().is_empty());

    let report: Value = serde_json::from_str(&stdout_of(&output)).unwrap();
    assert!(report["summary"]["failed"].as_u64().unwrap() >= 1);
    assert_eq!(env.read(".aid.json"), "{ broken json");
}

#[test]
fn doctor_fix_removes_stale_temp_files_and_corrupt_cache_only() {
    let env = Env::new("doctor-fix");
    env.seed_tokens("tok-keep", 3_600_000, None);
    let aidc_dir = env.config_home.join("aidc");
    std::fs::write(aidc_dir.join("tokens.json.123.tmp"), "leftover").unwrap();
    std::fs::write(aidc_dir.join("update-check.json"), "{bad").unwrap();
    env.write(".aid.json", "{ keep me even if corrupt }");

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&aidc_dir, std::fs::Permissions::from_mode(0o755)).unwrap();
        std::fs::set_permissions(env.tokens_path(), std::fs::Permissions::from_mode(0o644))
            .unwrap();

        // Without --fix, permissions must stay untouched (read-only guarantee).
        let _ = env.run(&["doctor", "--offline", "--check", "auth,filesystem"], &[]);
        let mode = std::fs::metadata(env.tokens_path())
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(
            mode, 0o644,
            "doctor without --fix must not chmod tokens.json"
        );
    }

    let output = env.run(
        &[
            "doctor",
            "--offline",
            "--json",
            "--fix",
            "--check",
            "auth,filesystem,updates",
        ],
        &[],
    );
    assert!(output.status.success(), "{}", stdout_of(&output));
    let report: Value = serde_json::from_str(&stdout_of(&output)).unwrap();
    assert!(!report["repairs"].as_array().unwrap().is_empty());

    // Safe repairs ran: temp file & corrupt update cache removed.
    assert!(!aidc_dir.join("tokens.json.123.tmp").exists());
    assert!(!aidc_dir.join("update-check.json").exists());
    // Sensitive / user files MUST remain untouched.
    assert!(env.tokens_path().exists());
    assert_eq!(env.read(".aid.json"), "{ keep me even if corrupt }");

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let tok_mode = std::fs::metadata(env.tokens_path())
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        let dir_mode = std::fs::metadata(&aidc_dir).unwrap().permissions().mode() & 0o777;
        assert_eq!(tok_mode, 0o600);
        assert_eq!(dir_mode, 0o700);
    }
}

#[test]
fn doctor_online_probes_issuer_and_does_not_clear_tokens_on_401() {
    let server = MockServer::start(vec![
        Route::json(
            "GET",
            "/.well-known/openid-configuration",
            200,
            r#"{"issuer":"http://127.0.0.1"}"#,
        ),
        Route::json("GET", "/me", 401, r#"{"error":"invalid_token"}"#),
    ]);
    let env = Env::new("doctor-online-401");
    env.seed_tokens("expired-on-server", 3_600_000, Some("ref-1"));

    let output = env.run(
        &["doctor", "--json", "--check", "network"],
        &[("AIDC_ISSUER", &server.base)],
    );
    assert_eq!(output.status.code(), Some(1));
    assert!(
        env.tokens_path().exists(),
        "doctor must not delete tokens.json when /me returns 401"
    );

    let report: Value = serde_json::from_str(&stdout_of(&output)).unwrap();
    let checks = report["checks"].as_array().unwrap();
    let reach = checks
        .iter()
        .find(|c| c["id"] == "network.issuer_reachability")
        .unwrap();
    let api = checks
        .iter()
        .find(|c| c["id"] == "network.api_session")
        .unwrap();
    assert_eq!(reach["status"], "pass");
    assert_eq!(api["status"], "fail");
}

#[test]
fn doctor_help_ignores_invalid_issuer() {
    let env = Env::new("doctor-help");
    let output = env.run(&["doctor", "--help"], &[("AIDC_ISSUER", "not-a-url")]);
    assert!(output.status.success());
    assert!(stdout_of(&output).contains("aid doctor [options]"));
}
