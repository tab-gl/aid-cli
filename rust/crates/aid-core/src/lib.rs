//! Ace ID core library.
//!
//! Owns everything that must survive the CLI shell swap: authentication and
//! OAuth flows, the API client, HTTP plumbing, the SDK toolchain, the token
//! store and its config layer, the terminal renderer used by SDK install
//! progress, update checks, and the C ABI (`ffi`) consumed by the Zig shell.
//!
//! NOT published to crates.io: `publish = false`. It exists only inside this
//! repository and ships as a static library linked into the Zig `aid` binary.

pub mod api;
pub mod auth;
pub mod config;
pub mod error;
pub mod ffi;
pub mod http;
pub mod project;
pub mod sdk;
pub mod terminal;
pub mod update;
pub mod util;

/// CLI version reported by `--version` and used by the update checker.
///
/// Single source of truth for both crates: the shell's `cli::version()`
/// reports the same string ("2.1.0") as before the split.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// The version string the update check compares against.
pub fn version() -> &'static str {
    VERSION
}
