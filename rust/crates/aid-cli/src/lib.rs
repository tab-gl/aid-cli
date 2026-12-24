//! Ace ID CLI v2 library.
//!
//! The binary in `src/main.rs` is a thin wrapper around [`cli::run`]. Keeping the
//! implementation in a library lets the integration tests exercise real command
//! flows against a local mock server.
//!
//! Since the aid-core split, this crate only owns the shell (argument parsing,
//! dispatch, doctor, help) plus the Rust terminal/cli plumbing it needs; the
//! core modules are re-exported below so every existing `aid_cli::…` path —
//! including the integration tests' imports — keeps resolving unchanged.

pub mod cli;
pub mod doctor;

pub use aid_core::api;
pub use aid_core::auth;
pub use aid_core::config;
pub use aid_core::error;
pub use aid_core::http;
pub use aid_core::project;
pub use aid_core::sdk;
pub use aid_core::terminal;
pub use aid_core::update;
pub use aid_core::util;

/// CLI version reported by `--version` (delegates to the pinned core version).
pub fn version() -> &'static str {
    aid_core::version()
}
