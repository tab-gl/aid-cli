//! Integration tests for 2.1.0 features: named profiles, project registry,
//! SDK rename & version pinning, update channels, network diagnostics,
//! command discovery, accessibility flags, and cache dry-run.

mod support;

use std::fs;
use std::process::Output;

use serde_json::Value;
use support::{stderr_of, stdout_of, Env, MockServer, Route};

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
fn named_profiles_isolate_tokens_and_respect_env_precedence() {
    let env = Env::new("profiles");

    let created = env.run(
        &[
            "config",
            "profile",
            "create",
            "staging",
            "--issuer",
            "https://staging.identity.example",
            "--port",
            "9090",
            "--json",
        ],
        &[],
    );
    assert!(created.status.success(), "stderr: {}", stderr_of(&created));
    let created_doc = parse_json(&created);
    let staging_tokens = created_doc["tokens_file"].as_str().unwrap().to_string();
    assert!(staging_tokens.contains("staging"));
    assert_ne!(staging_tokens, env.tokens_path().display().to_string());

    // Switch active profile to staging.
    let switched = env.run(&["config", "profile", "use", "staging", "--json"], &[]);
    assert!(switched.status.success());

    // `config show` picks up staging issuer & isolated token path when env is empty.
    let show = env.run(&["config", "show", "--json"], &[]);
    assert!(show.status.success(), "stderr: {}", stderr_of(&show));
    let show_doc = parse_json(&show);
    assert_eq!(show_doc["profile"], "staging");
    assert_eq!(
        show_doc["values"]["issuer"],
        "https://staging.identity.example"
    );
    assert_eq!(show_doc["values"]["callback_port"], 9090);
    assert_eq!(show_doc["paths"]["tokens_file"], staging_tokens);

    // Explicit env overrides active profile issuer.
    let env_override = env.run(
        &["config", "show", "--json"],
        &[("AIDC_ISSUER", "https://override.identity.example")],
    );
    assert!(env_override.status.success());
    let ov_doc = parse_json(&env_override);
    assert_eq!(
        ov_doc["values"]["issuer"],
        "https://override.identity.example"
    );

    // Global `--profile default` selects default token path for one invocation.
    let def_show = env.run(&["--profile", "default", "config", "show", "--json"], &[]);
    assert!(def_show.status.success());
    assert_eq!(parse_json(&def_show)["profile"], "default");

    // Deleting built-in `default` fails; deleting `staging` succeeds and resets active to default.
    assert!(!env
        .run(&["config", "profile", "delete", "default"], &[])
        .status
        .success());
    assert!(env
        .run(
            &["config", "profile", "delete", "staging", "--purge-tokens"],
            &[]
        )
        .status
        .success());
    let cur = env.run(&["config", "profile", "current"], &[]);
    assert_eq!(stdout_of(&cur).trim(), "default");
}

#[test]
fn project_registry_tracks_switches_and_prunes_stale_entries() {
    let env = Env::new("projects");
    let app_a = env.dir.join("app-a");
    let app_b = env.dir.join("app-b");
    fs::create_dir_all(&app_a).unwrap();
    fs::create_dir_all(&app_b).unwrap();
    fs::write(
        app_a.join(".aid.json"),
        r#"{"app_id":"a1","app_name":"Alpha","issuer":"https://id.example"}"#,
    )
    .unwrap();
    fs::write(
        app_b.join(".aid.json"),
        r#"{"app_id":"b2","app_name":"Beta","issuer":"https://id.example"}"#,
    )
    .unwrap();

    assert!(env
        .run(
            &["project", "add", app_a.to_str().unwrap(), "--name", "alpha"],
            &[]
        )
        .status
        .success());
    assert!(env
        .run(
            &["project", "add", app_b.to_str().unwrap(), "--name", "beta"],
            &[]
        )
        .status
        .success());

    let sw = env.run(&["project", "switch", "alpha", "--print-path"], &[]);
    assert!(sw.status.success(), "stderr: {}", stderr_of(&sw));
    assert!(stdout_of(&sw).trim().ends_with("app-a"));

    let cur = parse_json(&env.run(&["project", "current", "--json"], &[]));
    assert_eq!(cur["source"], "registry");
    assert_eq!(cur["project"]["entry"]["name"], "alpha");

    // Delete app-b on disk; switching without --force fails, prune cleans it up.
    fs::remove_dir_all(&app_b).unwrap();
    assert!(!env
        .run(&["project", "switch", "beta"], &[])
        .status
        .success());
    let dry = parse_json(&env.run(&["project", "prune", "--dry-run", "--json"], &[]));
    assert_eq!(dry["removed"].as_array().unwrap().len(), 1);
    let pruned = parse_json(&env.run(&["project", "prune", "--json"], &[]));
    assert_eq!(pruned["removed"].as_array().unwrap().len(), 1);
    let listed = parse_json(&env.run(&["project", "list", "--json"], &[]));
    assert_eq!(listed["projects"].as_array().unwrap().len(), 1);
}

#[test]
fn sdk_rename_to_ace_id_and_version_pinning() {
    let env = Env::new("sdk-pin");
    env.write(
        "package.json",
        r#"{"name":"web","dependencies":{"react":"^19.0.0","ace-id":"^0.2.5"}}"#,
    );
    env.write(
        "node_modules/ace-id/package.json",
        r#"{"name":"ace-id","version":"0.2.5"}"#,
    );
    env.write(".aid.json", r#"{"app_id":"app_1","sdk":"ace-id"}"#);

    let st = parse_json(&env.run(&["sdk", "status", "--json"], &[]));
    assert_eq!(st["sdk"], "ace-id");
    assert_eq!(st["legacy_sdk_detected"], false);
    assert_eq!(st["installed_version"], "0.2.5");

    // Pin to 0.2.5 -> upgrade is blocked without --force.
    let pin = env.run(&["sdk", "pin", "0.2.5", "--json"], &[]);
    assert!(pin.status.success(), "stderr: {}", stderr_of(&pin));
    assert_eq!(parse_json(&pin)["pinned_version"], "0.2.5");
    let blocked = env.run(&["sdk", "upgrade"], &[]);
    assert!(!blocked.status.success());
    assert!(stderr_of(&blocked).contains("pinned to 0.2.5"));

    // Pinning to a different version reports mismatch in `sdk status`.
    assert!(env.run(&["sdk", "pin", "0.3.0"], &[]).status.success());
    let mismatch = parse_json(&env.run(&["sdk", "status", "--json"], &[]));
    assert_eq!(mismatch["pinned_version"], "0.3.0");
    assert!(mismatch["issues"]
        .as_array()
        .unwrap()
        .iter()
        .any(|i| i.as_str().unwrap_or("").contains("pinned to 0.3.0")));

    // Unpin clears the pin.
    let unpin = parse_json(&env.run(&["sdk", "unpin", "--json"], &[]));
    assert_eq!(unpin["previous_pin"], "0.3.0");
    assert!(unpin["pinned_version"].is_null());

    // Android project rejects unverified versions.
    let android = Env::new("sdk-android-pin");
    android.write("app/src/main/AndroidManifest.xml", "<manifest/>");
    android.write("app/src/main/java/Main.kt", "fun main() {}");
    assert!(!android.run(&["sdk", "pin", "9.9"], &[]).status.success());
    assert!(!android
        .run(&["sdk", "install", "9.9"], &[])
        .status
        .success());
}

#[test]
fn upgrade_channels_select_stable_vs_next_and_skip_drafts() {
    let server = MockServer::start(vec![Route::json(
        "GET",
        "/releases",
        200,
        r#"[
            {"tag_name":"v10.0.0","draft":true,"prerelease":false,"assets":[]},
            {"tag_name":"v9.9.0-rc.1","draft":false,"prerelease":true,"assets":[]},
            {"tag_name":"v9.9.0-rc.2","draft":false,"prerelease":true,"assets":[]},
            {"tag_name":"v9.8.0","draft":false,"prerelease":false,"assets":[]}
        ]"#,
    )]);
    let env = Env::new("channels");
    let url = format!("{}/releases", server.base);
    let extra = [("AIDC_UPDATE_URL", url.as_str())];

    let stable = parse_json(&env.run(
        &["upgrade", "--channel", "stable", "--check", "--json"],
        &extra,
    ));
    assert_eq!(stable["channel"], "stable");
    assert_eq!(stable["latest_version"], "9.8.0");
    assert_eq!(stable["update_available"], true);

    let next = parse_json(&env.run(
        &["upgrade", "--channel", "next", "--check", "--json"],
        &extra,
    ));
    assert_eq!(next["channel"], "next");
    assert_eq!(next["latest_version"], "9.9.0-rc.2");
    assert_eq!(next["update_available"], true);

    assert!(!env
        .run(&["upgrade", "--channel", "nightly", "--check"], &extra)
        .status
        .success());
}

#[test]
fn network_diagnose_redacts_proxy_credentials() {
    let server = MockServer::start(vec![Route::json(
        "GET",
        "/.well-known/openid-configuration",
        200,
        r#"{"issuer":"http://127.0.0.1"}"#,
    )]);
    let env = Env::new("net-diag");
    let out = env.run(
        &["network", "diagnose", "--json"],
        &[
            ("AIDC_ISSUER", &server.base),
            (
                "HTTPS_PROXY",
                "http://alice:super-secret-pass@proxy.example:8080",
            ),
        ],
    );
    assert!(out.status.success(), "stderr: {}", stderr_of(&out));
    let combined = format!("{}\n{}", stdout_of(&out), stderr_of(&out));
    assert!(
        !combined.contains("super-secret-pass"),
        "proxy password leaked!"
    );
    let doc = parse_json(&out);
    assert_eq!(doc["healthy"], true);
}

#[test]
fn discovery_accessibility_cache_dry_run_and_completions() {
    let env = Env::new("ux");
    let aidc = env.config_home.join("aidc");
    fs::create_dir_all(&aidc).unwrap();
    let cache = aidc.join("update-check.json");
    fs::write(&cache, "{}").unwrap();

    // cache clean --dry-run keeps the file.
    let dry = parse_json(&env.run(&["cache", "clean", "--dry-run", "--json"], &[]));
    assert_eq!(dry["dry_run"], true);
    assert!(cache.exists());

    // Typo suggestion appears on stderr; screen-reader mode uses plain ERROR prefix.
    let typo = env.run(&["--screen-reader", "upgarde"], &[]);
    assert_eq!(typo.status.code(), Some(1));
    let err = stderr_of(&typo);
    assert!(err.contains("ERROR ("));
    assert!(err.contains("upgrade"));
    assert!(!err.contains("\x1b["));

    // Search & examples & menu work cleanly non-interactively.
    let srch = stdout_of(&env.run(&["search", "proxy"], &[]));
    assert!(srch.contains("network"));
    let ex = stdout_of(&env.run(&["examples", "profile"], &[]));
    assert!(ex.contains("aid config profile create"));

    // Completions advertise new commands across all 4 shells.
    for shell in ["bash", "zsh", "fish", "powershell"] {
        let script = stdout_of(&env.run(&["completions", shell], &[]));
        for cmd in [
            "migrate", "project", "network", "menu", "search", "examples",
        ] {
            assert!(script.contains(cmd), "{shell} completion missing `{cmd}`");
        }
    }
}
