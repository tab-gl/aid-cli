//! The release lookup over real HTTP, against the shared mock server.

mod support;

use ace_id_cli::update::{fetch_latest, refresh_and_notice};
use support::{MockServer, Route};

#[test]
fn fetch_reads_only_the_tag_name() {
    let server = MockServer::start(vec![Route::json(
        "GET",
        "/releases/latest",
        200,
        r#"{"tag_name":"v2.0.2","name":"Ace ID CLI 2.0.2","body":"notes"}"#,
    )]);
    let tag = fetch_latest(&format!("{}/releases/latest", server.base));
    assert_eq!(tag.as_deref(), Some("v2.0.2"));
}

#[test]
fn server_errors_produce_no_notice() {
    let server = MockServer::start(vec![Route::json("GET", "/releases/latest", 503, "")]);
    assert!(fetch_latest(&format!("{}/releases/latest", server.base)).is_none());
}

#[test]
fn malformed_responses_produce_no_notice() {
    let server = MockServer::start(vec![Route::json(
        "GET",
        "/releases/latest",
        200,
        r#"{"tag_name":42}"#,
    )]);
    assert!(fetch_latest(&format!("{}/releases/latest", server.base)).is_none());
}

#[test]
fn an_available_update_is_reported_end_to_end() {
    let server = MockServer::start(vec![Route::json(
        "GET",
        "/releases/latest",
        200,
        r#"{"tag_name":"v9.9.9"}"#,
    )]);
    let dir = std::env::temp_dir().join(format!("ace-update-e2e-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join("update-check.json");

    let url = format!("{}/releases/latest", server.base);
    let message = refresh_and_notice(&file, 1_000_000_000, "2.0.1", || fetch_latest(&url))
        .expect("a newer release must be reported");
    assert!(message.contains("2.0.1 -> 9.9.9"), "{message}");
    std::fs::remove_dir_all(&dir).ok();
}
