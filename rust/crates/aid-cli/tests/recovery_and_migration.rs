//! Recovery, rollback, migration, and doctor repair-preview tests.

mod support;

use std::fs;
use std::process::Output;

use aid_cli::cli::commands::upgrade::{
    find_latest_backup, replace_binary_with_rollback, rollback_guidance, rollback_latest_backup,
};
use serde_json::Value;
use support::{stderr_of, stdout_of, Env};

fn parse_json(out: &Output) -> Value {
    serde_json::from_str(&stdout_of(out)).unwrap_or_else(|err| {
        panic!(
            "invalid JSON ({err}):\nstdout: {}\nstderr: {}",
            stdout_of(out),
            stderr_of(out)
        )
    })
}

#[test]
fn migrate_copies_legacy_tokens_without_overwriting_existing_and_updates_aid_json() {
    let env = Env::new("migrate");
    let legacy_dir = env.config_home.join("ace-id-cli");
    fs::create_dir_all(&legacy_dir).expect("create legacy dir");
    let legacy_token = r#"{"access_token":"legacy-tok","issuer":"https://example.test"}"#;
    fs::write(legacy_dir.join("tokens.json"), legacy_token).expect("write legacy tokens");

    env.write(
        "package.json",
        r#"{"name":"demo","dependencies":{"ace-id-sdk":"^0.1.0"}}"#,
    );
    env.write(
        ".aid.json",
        r#"{"app_id":"app_1","sdk":"ace-id-sdk","sdk_version":"0.1.0"}"#,
    );

    // Dry run previews changes without mutating files.
    let dry = env.run(&["migrate", "apply", "--dry-run", "--json"], &[]);
    assert!(dry.status.success(), "stderr: {}", stderr_of(&dry));
    let dry_doc = parse_json(&dry);
    assert_eq!(dry_doc["dry_run"], true);
    assert!(!env.tokens_path().exists());
    assert!(env.read(".aid.json").contains("ace-id-sdk"));

    // Apply copies legacy tokens and rewrites .aid.json `sdk` -> `ace-id`.
    let applied = env.run(&["migrate", "apply", "--yes", "--json"], &[]);
    assert!(applied.status.success(), "stderr: {}", stderr_of(&applied));
    let applied_doc = parse_json(&applied);
    assert_eq!(applied_doc["auth_preserved"], true);
    assert_eq!(
        fs::read_to_string(env.tokens_path()).expect("read copied tokens"),
        legacy_token
    );
    let updated_cfg: Value = serde_json::from_str(&env.read(".aid.json")).expect("parse .aid.json");
    assert_eq!(updated_cfg["sdk"], "ace-id");

    // Existing package.json `ace-id-sdk` stays flagged with manual command.
    let cmds = applied_doc["commands"].as_array().expect("commands array");
    assert!(cmds.iter().any(|c| c
        .as_str()
        .unwrap_or("")
        .contains("npm uninstall ace-id-sdk")));

    // Existing tokens.json is NEVER overwritten on a subsequent run.
    let newer_token = r#"{"access_token":"newer-tok","issuer":"https://example.test"}"#;
    fs::write(env.tokens_path(), newer_token).expect("write newer tokens");
    let second = env.run(&["migrate", "apply", "--yes", "--json"], &[]);
    assert!(second.status.success());
    assert_eq!(
        fs::read_to_string(env.tokens_path()).expect("read newer tokens"),
        newer_token
    );
}

#[test]
fn standalone_binary_replace_and_rollback_helpers_work() {
    let env = Env::new("rollback");
    let bin = env.dir.join("aid-test-bin");
    fs::write(&bin, b"v2.0.2-binary-payload").expect("write v1 bin");

    // Replace while keeping backup simulates a recoverable upgrade.
    let backup = replace_binary_with_rollback(&bin, b"v2.1.0-binary-payload", true)
        .expect("replace")
        .expect("backup path");
    assert!(backup.exists());
    assert_eq!(fs::read(&bin).unwrap(), b"v2.1.0-binary-payload");
    assert_eq!(find_latest_backup(&bin).as_deref(), Some(backup.as_path()));

    // Rolling back restores v2.0.2 payload and removes backup file.
    rollback_latest_backup(&bin).expect("rollback");
    assert_eq!(fs::read(&bin).unwrap(), b"v2.0.2-binary-payload");
    assert!(find_latest_backup(&bin).is_none());

    // Rolling back with no backup fails cleanly.
    assert!(rollback_latest_backup(&bin).is_err());

    // Normal replacement without keep_backup cleans up its backup file.
    let none_backup =
        replace_binary_with_rollback(&bin, b"v2.1.0-clean", false).expect("replace clean");
    assert!(none_backup.is_none());
    assert_eq!(fs::read(&bin).unwrap(), b"v2.1.0-clean");
    assert!(find_latest_backup(&bin).is_none());

    // Delegated manager rollback guidance is present for every supported source.
    assert!(rollback_guidance("npm").contains("@tab-gl/aid-cli@"));
    assert!(rollback_guidance("cargo").contains("cargo install aid-cli"));
    assert!(rollback_guidance("homebrew").contains("brew"));
    assert!(rollback_guidance("scoop").contains("scoop reset aid@"));
}

#[test]
fn doctor_fix_dry_run_previews_without_mutating_and_report_is_markdown() {
    let env = Env::new("doctor-preview");
    let aidc = env.config_home.join("aidc");
    fs::create_dir_all(&aidc).expect("create aidc");
    let stray = aidc.join("stray.tmp");
    fs::write(&stray, "leftover").expect("write stray tmp");

    // Dry run lists planned repair and leaves stray.tmp untouched.
    let dry = env.run(
        &[
            "doctor",
            "--offline",
            "--fix",
            "--dry-run",
            "--json",
            "--check",
            "filesystem",
        ],
        &[],
    );
    let dry_doc = parse_json(&dry);
    assert_eq!(dry_doc["dry_run"], true);
    let planned = dry_doc["planned_repairs"].as_array().expect("planned");
    assert!(!planned.is_empty(), "expected planned repairs: {dry_doc}");
    assert_eq!(dry_doc["repairs"].as_array().unwrap().len(), 0);
    assert!(stray.exists(), "dry run must not delete stray.tmp");

    // Applying with --yes removes stray.tmp.
    let fix = env.run(
        &[
            "doctor",
            "--offline",
            "--fix",
            "--yes",
            "--json",
            "--check",
            "filesystem",
        ],
        &[],
    );
    let fix_doc = parse_json(&fix);
    assert!(!fix_doc["repairs"].as_array().unwrap().is_empty());
    assert!(!stray.exists(), "--fix --yes should delete stray.tmp");

    // Copyable Markdown report emits fenced markdown block without secrets.
    let report = env.run(
        &["doctor", "--offline", "--report", "--check", "environment"],
        &[],
    );
    assert!(report.status.success());
    let md = stdout_of(&report);
    assert!(md.contains("```markdown"));
    assert!(md.contains("## Ace ID CLI Diagnostic Report"));
}

#[test]
fn corrupted_configs_fail_cleanly_without_panics() {
    let env = Env::new("corrupt");
    let aidc = env.config_home.join("aidc");
    fs::create_dir_all(&aidc).expect("create aidc");
    fs::write(aidc.join("profiles.json"), "{not-valid-json").expect("write bad profiles");
    fs::write(aidc.join("tokens.json"), "{broken").expect("write bad tokens");
    env.write(".aid.json", "{broken");

    let val = env.run(&["config", "validate", "--json"], &[]);
    assert_eq!(val.status.code(), Some(1));
    let doc = parse_json(&val);
    assert_eq!(doc["valid"], false);
    let errs = doc["errors"].as_array().unwrap();
    assert!(errs.iter().any(|e| e["key"] == "profiles.json"));
    assert!(errs.iter().any(|e| e["key"] == ".aid.json"));

    // Doctor reports corrupt files cleanly with structured JSON (no panic).
    let doc_out = env.run(
        &[
            "doctor",
            "--offline",
            "--json",
            "--check",
            "auth,project,configuration",
        ],
        &[],
    );
    assert_eq!(doc_out.status.code(), Some(1));
    let report = parse_json(&doc_out);
    assert!(report["summary"]["failed"].as_u64().unwrap_or(0) > 0);
}
