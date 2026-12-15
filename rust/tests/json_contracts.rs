//! JSON contract tests verifying stable `schema_version`, keys, exit codes,
//! and structured error responses across CLI commands.

mod support;

use std::process::Output;

use serde_json::Value;
use support::{stderr_of, stdout_of, Env, MockServer, Route};

fn parse_stdout_json(out: &Output) -> Value {
    let raw = stdout_of(out);
    serde_json::from_str(&raw).unwrap_or_else(|err| {
        panic!(
            "stdout was not valid JSON ({err}):\nstdout:\n{raw}\nstderr:\n{}",
            stderr_of(out)
        )
    })
}

#[test]
fn read_only_commands_emit_schema_v1_json_and_zero_ansi() {
    let server = MockServer::start(vec![
        Route::json(
            "GET",
            "/latest",
            200,
            r#"{"tag_name":"v9.9.9","assets":[]}"#,
        ),
        Route::json(
            "GET",
            "/.well-known/openid-configuration",
            200,
            r#"{"issuer":"http://127.0.0.1"}"#,
        ),
    ]);
    let env = Env::new("json-contracts");
    let update_url = format!("{}/latest", server.base);
    let extra = [
        ("AIDC_ISSUER", server.base.as_str()),
        ("AIDC_UPDATE_URL", update_url.as_str()),
    ];

    let cases: &[(&[&str], &[&str])] = &[
        (
            &["doctor", "--offline", "--json"],
            &[
                "schema_version",
                "cli_version",
                "profile",
                "summary",
                "checks",
            ],
        ),
        (
            &["config", "show", "--json"],
            &["schema_version", "profile", "values", "sources", "paths"],
        ),
        (
            &["config", "validate", "--json"],
            &["schema_version", "valid", "errors", "warnings"],
        ),
        (
            &["config", "path", "--json"],
            &[
                "schema_version",
                "config_dir",
                "tokens_file",
                "update_cache",
            ],
        ),
        (
            &["config", "profile", "list", "--json"],
            &["schema_version", "active", "profiles"],
        ),
        (
            &["config", "profile", "current", "--json"],
            &["schema_version", "profile", "tokens_file"],
        ),
        (
            &["cache", "status", "--json"],
            &["schema_version", "directory", "total_bytes", "entries"],
        ),
        (
            &["cache", "clean", "--dry-run", "--json"],
            &["schema_version", "dry_run", "removed", "freed_bytes"],
        ),
        (
            &["upgrade", "--check", "--json"],
            &[
                "schema_version",
                "channel",
                "current_version",
                "latest_version",
                "update_available",
                "install_source",
                "upgraded",
            ],
        ),
        (
            &["sdk", "status", "--json"],
            &[
                "schema_version",
                "project_type",
                "sdk",
                "sdk_mode",
                "legacy_sdk_detected",
                "issues",
            ],
        ),
        (
            &["migrate", "status", "--json"],
            &[
                "schema_version",
                "mode",
                "config_dir",
                "auth_preserved",
                "items",
            ],
        ),
        (
            &["project", "list", "--json"],
            &["schema_version", "projects"],
        ),
        (
            &["project", "current", "--json"],
            &["schema_version", "source", "project"],
        ),
        (
            &["network", "diagnose", "--json"],
            &["schema_version", "target", "healthy", "summary", "checks"],
        ),
        (
            &["search", "doctor", "--json"],
            &["schema_version", "query", "matches"],
        ),
        (
            &["examples", "sdk", "--json"],
            &["schema_version", "entries"],
        ),
        (
            &["suggest", "doc", "--json"],
            &["schema_version", "suggestions"],
        ),
    ];

    for (args, required_keys) in cases {
        let out = env.run(args, &extra);
        assert!(
            out.status.success(),
            "command {args:?} exited {:?}\nstdout: {}\nstderr: {}",
            out.status.code(),
            stdout_of(&out),
            stderr_of(&out)
        );
        let raw = stdout_of(&out);
        assert!(
            !raw.contains("\x1b["),
            "command {args:?} leaked ANSI escapes into JSON stdout"
        );
        let doc = parse_stdout_json(&out);
        assert_eq!(doc["schema_version"], 1, "command {args:?}");
        for key in *required_keys {
            assert!(
                doc.get(*key).is_some(),
                "command {args:?} missing key `{key}` in {doc}"
            );
        }
    }
}

#[test]
fn structured_json_errors_and_exit_codes_are_consistent() {
    let env = Env::new("json-errors");
    let extra = [("AIDC_ERROR_FORMAT", "json")];

    let out = env.run(&["doctr"], &extra);
    assert_eq!(out.status.code(), Some(1));
    assert!(stdout_of(&out).trim().is_empty());
    let err_doc: Value = serde_json::from_str(&stderr_of(&out))
        .unwrap_or_else(|e| panic!("stderr not JSON ({e}): {}", stderr_of(&out)));
    assert_eq!(err_doc["schema_version"], 1);
    assert!(err_doc["error"]["code"].is_string());
    assert!(err_doc["error"]["message"]
        .as_str()
        .unwrap_or("")
        .contains("doctr"));
    assert!(err_doc["error"]["suggestion"]
        .as_str()
        .unwrap_or("")
        .contains("doctor"));
    assert!(err_doc["error"]["doc_url"]
        .as_str()
        .unwrap_or("")
        .starts_with("https://"));

    // Invalid config emits non-zero exit code with JSON error envelope.
    let bad = env.run(&["--profile", "../escape", "config", "show"], &extra);
    assert_eq!(bad.status.code(), Some(1));
    let bad_doc: Value = serde_json::from_str(&stderr_of(&bad)).expect("json error");
    assert_eq!(bad_doc["schema_version"], 1);
    assert!(bad_doc["error"]["code"].is_string());

    // Invalid doctor category fails cleanly with exit code 1.
    let bad_cat = env.run(&["doctor", "--check", "nonexistent"], &extra);
    assert_eq!(bad_cat.status.code(), Some(1));
}
