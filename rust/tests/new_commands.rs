//! Integration tests for Batch 5 commands: `completions`, `config`, `cache`,
//! `upgrade`, strict argument validation, and uniform `--help`/`-h`.

mod support;

use serde_json::Value;
use support::{stderr_of, stdout_of, Env, MockServer, Route};

fn parse_json(output: &std::process::Output) -> Value {
    let text = stdout_of(output);
    serde_json::from_str(&text)
        .unwrap_or_else(|err| panic!("expected JSON stdout, got {text:?} ({err})"))
}

#[test]
fn completions_generate_scripts_for_all_shells() {
    let env = Env::new("completions");
    for (shell, marker) in [
        ("bash", "complete -F _aid_completions aid ace-id aidc"),
        ("zsh", "#compdef aid ace-id aidc"),
        ("fish", "complete -c $bin"),
        ("powershell", "Register-ArgumentCompleter"),
    ] {
        let out = env.run(&["completions", shell], &[]);
        assert!(out.status.success(), "{shell}: {}", stderr_of(&out));
        let text = stdout_of(&out);
        assert!(text.contains(marker), "{shell} missing {marker}");
        assert!(text.contains("doctor"), "{shell} missing doctor");
        assert!(text.contains("upgrade"), "{shell} missing upgrade");
    }

    let bad = env.run(&["completions", "tcsh"], &[]);
    assert_eq!(bad.status.code(), Some(1));
    assert!(stderr_of(&bad).contains("Unsupported shell"));
}

#[test]
fn config_show_redacts_proxy_credentials_and_validate_catches_errors() {
    let env = Env::new("config");
    let out = env.run(
        &["config", "show", "--json"],
        &[
            ("AIDC_PORT", "8123"),
            (
                "HTTPS_PROXY",
                "http://alice:super-secret-pw@proxy.example:8080",
            ),
        ],
    );
    assert!(out.status.success(), "stderr: {}", stderr_of(&out));
    let raw = stdout_of(&out);
    assert!(!raw.contains("super-secret-pw"), "proxy password leaked!");
    let doc: Value = serde_json::from_str(&raw).unwrap();
    assert_eq!(doc["schema_version"], 1);
    assert_eq!(doc["values"]["callback_port"], 8123);
    assert_eq!(doc["sources"]["callback_port"], "env");
    assert_eq!(doc["sources"]["issuer"], "default");
    assert!(doc["values"]["https_proxy"]
        .as_str()
        .unwrap()
        .contains("[REDACTED]"));

    let path_out = env.run(&["config", "path", "--json"], &[]);
    assert!(path_out.status.success());
    let path_doc = parse_json(&path_out);
    assert!(path_doc["tokens_file"]
        .as_str()
        .unwrap()
        .ends_with("tokens.json"));

    let ok_val = env.run(&["config", "validate", "--json"], &[]);
    assert!(ok_val.status.success(), "stderr: {}", stderr_of(&ok_val));
    assert_eq!(parse_json(&ok_val)["valid"], true);

    let bad_val = env.run(
        &["config", "validate", "--json"],
        &[
            ("AIDC_PORT", "99999"),
            ("AIDC_ISSUER", "http://insecure.example.com"),
        ],
    );
    assert_eq!(bad_val.status.code(), Some(1));
    let bad_doc = parse_json(&bad_val);
    assert_eq!(bad_doc["valid"], false);
    assert!(bad_doc["errors"].as_array().unwrap().len() >= 2);
}

#[test]
fn cache_clean_removes_cache_and_tmp_but_preserves_tokens() {
    let env = Env::new("cache");
    env.seed_tokens("keep-this-token", 3_600_000, Some("keep-refresh"));
    let aidc = env.config_home.join("aidc");
    std::fs::write(
        aidc.join("update-check.json"),
        r#"{"checked_at_ms":1,"latest":"2.0.2"}"#,
    )
    .unwrap();
    std::fs::write(aidc.join("leftover.tmp"), "scratch").unwrap();
    std::fs::write(aidc.join("tokens.json.lock"), "{}").unwrap();
    env.write(".aid.json", r#"{"app_id":"a1"}"#);

    let status = env.run(&["cache", "status", "--json"], &[]);
    assert!(status.status.success(), "stderr: {}", stderr_of(&status));
    let sdoc = parse_json(&status);
    assert_eq!(sdoc["entries"].as_array().unwrap().len(), 2);

    let clean_update = env.run(&["cache", "clean", "--update", "--json"], &[]);
    assert!(clean_update.status.success());
    assert!(!aidc.join("update-check.json").exists());
    assert!(aidc.join("leftover.tmp").exists());

    let clean_all = env.run(&["cache", "clean", "--json"], &[]);
    assert!(clean_all.status.success());
    assert!(!aidc.join("leftover.tmp").exists());

    // Critical files must remain untouched.
    assert!(aidc.join("tokens.json").exists());
    assert!(aidc.join("tokens.json.lock").exists());
    assert!(env.exists(".aid.json"));
}

#[test]
fn upgrade_check_online_and_offline() {
    let server = MockServer::start(vec![Route::json(
        "GET",
        "/latest",
        200,
        r#"{"tag_name":"v9.9.9","assets":[]}"#,
    )]);
    let env = Env::new("upgrade");
    let url = format!("{}/latest", server.base);
    let out = env.run(
        &["upgrade", "--check", "--json"],
        &[("AIDC_UPDATE_URL", &url)],
    );
    assert!(out.status.success(), "stderr: {}", stderr_of(&out));
    let doc = parse_json(&out);
    assert_eq!(doc["schema_version"], 1);
    assert_eq!(doc["latest_version"], "9.9.9");
    assert_eq!(doc["update_available"], true);
    assert_eq!(doc["upgraded"], false);

    // Offline check without cache succeeds with null latest_version.
    let offline = env.run(&["upgrade", "--check", "--offline", "--json"], &[]);
    assert!(offline.status.success(), "stderr: {}", stderr_of(&offline));
    assert_eq!(parse_json(&offline)["offline"], true);
    assert_eq!(server.requests_to("GET", "/latest").len(), 1);

    // Invalid version rejected before network call.
    let invalid = env.run(&["upgrade", "--version", "not-a-semver"], &[]);
    assert_eq!(invalid.status.code(), Some(1));
    assert_eq!(server.requests_to("GET", "/latest").len(), 1);
}

#[test]
fn login_and_logout_reject_extra_args_and_every_command_supports_help() {
    let env = Env::new("help-and-strict");
    assert_eq!(env.run(&["login", "--bogus"], &[]).status.code(), Some(1));
    assert_eq!(env.run(&["logout", "extra"], &[]).status.code(), Some(1));

    // Even with an invalid AIDC_ISSUER, `--help` / `-h` exits 0 cleanly.
    let bad_env = [("AIDC_ISSUER", "not-a-url")];
    let cases: [&[&str]; 18] = [
        &["--help"],
        &["-h"],
        &["login", "--help"],
        &["logout", "-h"],
        &["whoami", "--help"],
        &["test-auth", "--help"],
        &["setup", "--help"],
        &["link", "--help"],
        &["sync", "--help"],
        &["doctor", "--help"],
        &["sdk", "--help"],
        &["sdk", "status", "--help"],
        &["config", "--help"],
        &["cache", "--help"],
        &["upgrade", "--help"],
        &["completions", "--help"],
        &["apps", "list", "--help"],
        &["clients", "delete", "--help"],
    ];
    for args in cases {
        let out = env.run(args, &bad_env);
        assert!(
            out.status.success(),
            "{args:?} failed with stderr: {}",
            stderr_of(&out)
        );
    }
}
