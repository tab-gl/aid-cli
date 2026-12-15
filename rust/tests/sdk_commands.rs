//! Integration tests for `aid sdk` commands, `aid sync --json`, and `aid link --force` recovery.

mod support;

use serde_json::{json, Value};
use support::{stderr_of, stdout_of, Env, MockServer, Route};

fn parse_json(output: &std::process::Output) -> Value {
    let text = stdout_of(output);
    serde_json::from_str(&text)
        .unwrap_or_else(|err| panic!("expected JSON, got {text:?} ({err})"))
}

#[test]
fn sdk_status_json_reports_compatible_and_incompatible_js_sdks() {
    let env = Env::new("sdk-status-js");
    env.write(
        "package.json",
        r#"{"name":"demo","dependencies":{"next":"14.0.0","ace-id-sdk":"^1.2.0"}}"#,
    );
    env.write(
        "node_modules/ace-id-sdk/package.json",
        r#"{"name":"ace-id-sdk","version":"1.5.0"}"#,
    );

    let out = env.run(&["sdk", "status", "--json"], &[]);
    assert!(out.status.success(), "stderr: {}", stderr_of(&out));
    let doc = parse_json(&out);
    assert_eq!(doc["schema_version"], 1);
    assert_eq!(doc["project_type"], "next");
    assert_eq!(doc["sdk"], "ace-id-sdk");
    assert_eq!(doc["sdk_mode"], "build");
    assert_eq!(doc["declared_version"], "^1.2.0");
    assert_eq!(doc["installed_version"], "1.5.0");
    assert_eq!(doc["compatible"], true);
    assert_eq!(doc["issues"].as_array().unwrap().len(), 0);

    // Lower-bound violation: 1.0.0 does not satisfy ^1.2.0.
    env.write(
        "node_modules/ace-id-sdk/package.json",
        r#"{"name":"ace-id-sdk","version":"1.0.0"}"#,
    );
    let out = env.run(&["sdk", "status", "--json"], &[]);
    assert!(out.status.success());
    let doc = parse_json(&out);
    assert_eq!(doc["compatible"], false);
    assert!(!doc["issues"].as_array().unwrap().is_empty());
}

#[test]
fn sdk_status_json_detects_missing_android_artifact_and_escaping_path() {
    let env = Env::new("sdk-status-android");
    env.write("app/src/main/AndroidManifest.xml", "<manifest/>");

    let out = env.run(&["sdk", "status", "--json"], &[]);
    assert!(out.status.success(), "stderr: {}", stderr_of(&out));
    let doc = parse_json(&out);
    assert_eq!(doc["sdk_mode"], "android");
    assert_eq!(doc["artifact_verified"], false);
    assert!(doc["issues"][0].as_str().unwrap().contains("missing"));

    // Escaping sdk_path in .aid.json is flagged explicitly.
    env.write(".aid.json", r#"{"sdk_path":"../../outside.aar"}"#);
    let out = env.run(&["sdk", "status", "--json"], &[]);
    assert!(out.status.success());
    let doc = parse_json(&out);
    assert!(doc["issues"][0].as_str().unwrap().contains("escapes"));
}

#[test]
fn sdk_help_and_unknown_subcommand() {
    let env = Env::new("sdk-help");
    let out = env.run(&["sdk", "--help"], &[]);
    assert!(out.status.success());
    assert!(stdout_of(&out).contains("Usage: aid sdk"));

    let out = env.run(&["sdk", "bogus"], &[]);
    assert_eq!(out.status.code(), Some(1));
    assert!(stderr_of(&out).contains("Unknown sdk subcommand"));
}

#[test]
fn link_force_overwrites_corrupt_aid_json() {
    let server = MockServer::start(vec![Route::json(
        "GET",
        "/apps/app-1",
        200,
        r#"{"id":"app-1","name":"Demo"}"#,
    )]);
    let env = Env::new("link-force-corrupt");
    env.seed_tokens("tok-valid", 3_600_000, None);
    env.write(".aid.json", "{broken json");

    let out = env.run(
        &["link", "app-1", "--force"],
        &[("AIDC_ISSUER", &server.base)],
    );
    assert!(out.status.success(), "stderr: {}", stderr_of(&out));
    let saved: Value = serde_json::from_str(&env.read(".aid.json")).unwrap();
    assert_eq!(saved["app_id"], "app-1");
}

#[test]
fn sync_dry_run_json_outputs_planned_changes() {
    let server = MockServer::start(vec![Route::json(
        "GET",
        "/apps/app-1",
        200,
        r#"{"id":"app-1","name":"Renamed"}"#,
    )]);
    let env = Env::new("sync-json");
    env.seed_tokens("tok-valid", 3_600_000, None);
    env.write(
        ".aid.json",
        &json!({
            "issuer": server.base,
            "app_id": "app-1",
            "app_name": "Original"
        })
        .to_string(),
    );

    let out = env.run(
        &["sync", "--dry-run", "--json"],
        &[("AIDC_ISSUER", &server.base)],
    );
    assert!(out.status.success(), "stderr: {}", stderr_of(&out));
    let doc = parse_json(&out);
    assert_eq!(doc["schema_version"], 1);
    assert_eq!(doc["dry_run"], true);
    assert_eq!(doc["applied"], false);
    assert_eq!(doc["changes"].as_array().unwrap().len(), 1);
    assert_eq!(doc["changes"][0]["field"], "Application name");
}
