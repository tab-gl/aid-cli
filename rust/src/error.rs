//! Structured error type with human-friendly guidance, error codes, and docs links.
//!
//! Every `AidError` preserves the exact underlying user-visible `message` (so
//! scripting contracts and existing assertions remain intact) while enriching
//! rendered failures with a stable machine-readable code, actionable suggested
//! fix, diagnostic command hint, and documentation link.

use std::fmt;

use serde_json::{json, Value};

pub const DOCS_TROUBLESHOOTING_URL: &str = "https://docs.ace-base.cc/cli/troubleshooting";

/// Machine-readable failure classification so internal callers and structured
/// error renderers do not rely solely on fragile string matching.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ErrorKind {
    #[default]
    General,
    InvalidFileType,
    InvalidJson,
    InvalidTokenData,
    SessionInvalid,
    SessionExpired,
    AuthRequired,
    LockTimeout,
    NetworkTimeout,
    NetworkError,
    ConfigInvalid,
    ProjectNotLinked,
    SdkError,
    UpgradeError,
    ChecksumMismatch,
    Usage,
    UnknownCommand,
    NotFound,
    Cancelled,
}

/// Enriched human- and machine-readable details derived from an [`AidError`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ErrorDetails {
    pub code: &'static str,
    pub title: &'static str,
    pub message: String,
    pub suggestion: Option<String>,
    pub hint_command: Option<String>,
    pub doc_url: String,
}

impl ErrorDetails {
    pub fn to_json(&self) -> Value {
        json!({
            "schema_version": 1,
            "error": {
                "code": self.code,
                "title": self.title,
                "message": self.message,
                "suggestion": self.suggestion,
                "hint_command": self.hint_command,
                "doc_url": self.doc_url,
            }
        })
    }
}

/// A user-facing CLI failure.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AidError {
    message: String,
    kind: ErrorKind,
    silent: bool,
    code: Option<&'static str>,
    suggestion: Option<String>,
    hint_command: Option<String>,
    doc_slug: Option<&'static str>,
}

impl AidError {
    pub fn new(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            kind: ErrorKind::General,
            silent: false,
            code: None,
            suggestion: None,
            hint_command: None,
            doc_slug: None,
        }
    }

    pub fn with_kind(kind: ErrorKind, message: impl Into<String>) -> Self {
        Self {
            kind,
            ..Self::new(message)
        }
    }

    pub fn with_code(mut self, code: &'static str) -> Self {
        self.code = Some(code);
        self
    }

    pub fn with_suggestion(mut self, suggestion: impl Into<String>) -> Self {
        self.suggestion = Some(suggestion.into());
        self
    }

    pub fn with_hint(mut self, command: impl Into<String>) -> Self {
        self.hint_command = Some(command.into());
        self
    }

    pub fn with_doc_slug(mut self, slug: &'static str) -> Self {
        self.doc_slug = Some(slug);
        self
    }

    /// Build a failure whose details were already printed (e.g. `aid doctor`).
    pub fn silent() -> Self {
        Self {
            silent: true,
            ..Self::new(String::new())
        }
    }

    pub fn message(&self) -> &str {
        &self.message
    }

    pub fn kind(&self) -> ErrorKind {
        self.kind
    }

    pub fn is_silent(&self) -> bool {
        self.silent
    }

    /// Resolve a stable error code, title, suggestion, diagnostic command, and
    /// documentation anchor using explicit fields first and pattern inference
    /// second.
    pub fn details(&self) -> ErrorDetails {
        let lower = self.message.to_ascii_lowercase();
        let inferred = self.infer(&lower);
        let code = self.code.unwrap_or(inferred.0);
        let title = inferred.1;
        let suggestion = self
            .suggestion
            .clone()
            .or_else(|| inferred.2.map(str::to_string));
        let hint_command = self
            .hint_command
            .clone()
            .or_else(|| inferred.3.map(str::to_string));
        let slug = self.doc_slug.unwrap_or(inferred.4);
        ErrorDetails {
            code,
            title,
            message: self.message.clone(),
            suggestion,
            hint_command,
            doc_url: format!("{DOCS_TROUBLESHOOTING_URL}#{slug}"),
        }
    }

    fn infer(
        &self,
        lower: &str,
    ) -> (
        &'static str,
        &'static str,
        Option<&'static str>,
        Option<&'static str>,
        &'static str,
    ) {
        match self.kind {
            ErrorKind::AuthRequired => (
                "AUTH_NOT_SIGNED_IN",
                "Authentication required",
                Some("Run `aid login` to sign in with your Ace ID account."),
                Some("aid doctor --check auth"),
                "authentication",
            ),
            ErrorKind::SessionExpired | ErrorKind::SessionInvalid => (
                "AUTH_SESSION_EXPIRED",
                "Authentication failed",
                Some("Run `aid login` to create a fresh session."),
                Some("aid doctor --check auth"),
                "authentication",
            ),
            ErrorKind::InvalidTokenData => (
                "AUTH_TOKEN_CORRUPT",
                "Invalid session file",
                Some("Run `aid logout && aid login` to recreate your local session."),
                Some("aid doctor --check auth"),
                "authentication",
            ),
            ErrorKind::InvalidFileType => (
                "FS_INVALID_FILE_TYPE",
                "Unsafe file type",
                Some("Replace the symlink or special file with a regular private file."),
                Some("aid doctor --check filesystem"),
                "filesystem",
            ),
            ErrorKind::InvalidJson => (
                "CFG_INVALID_JSON",
                "Malformed JSON file",
                Some("Inspect the JSON file for syntax errors or run `aid config validate`."),
                Some("aid doctor --check configuration,project"),
                "configuration",
            ),
            ErrorKind::LockTimeout => (
                "AUTH_LOCK_TIMEOUT",
                "Session lock busy",
                Some("Wait for the other `aid` command to finish, then retry."),
                Some("aid doctor --check auth"),
                "authentication",
            ),
            ErrorKind::NetworkTimeout => (
                "NET_TIMEOUT",
                "Request timed out",
                Some("Check network/proxy connectivity or raise `AIDC_REQUEST_TIMEOUT_MS`."),
                Some("aid network diagnose"),
                "network",
            ),
            ErrorKind::NetworkError => (
                "NET_REQUEST_FAILED",
                "Network request failed",
                Some("Verify connectivity, DNS, TLS, and proxy settings."),
                Some("aid network diagnose"),
                "network",
            ),
            ErrorKind::ConfigInvalid => (
                "CFG_INVALID",
                "Invalid configuration",
                Some("Review your `AIDC_*` variables or active profile settings."),
                Some("aid config validate"),
                "configuration",
            ),
            ErrorKind::ProjectNotLinked => (
                "PRJ_NOT_LINKED",
                "Project not linked",
                Some("Run `aid setup` or `aid link <app_id>` inside your project folder."),
                Some("aid doctor --check project"),
                "project",
            ),
            ErrorKind::SdkError => (
                "SDK_ERROR",
                "SDK operation failed",
                Some("Check `aid sdk status` or run `aid sdk repair`."),
                Some("aid doctor --check sdk"),
                "sdk",
            ),
            ErrorKind::ChecksumMismatch => (
                "UPG_CHECKSUM_MISMATCH",
                "Checksum verification failed",
                Some("Retry the download or inspect `SHA256SUMS` before installing."),
                Some("aid upgrade --check"),
                "rollback",
            ),
            ErrorKind::UpgradeError => (
                "UPG_FAILED",
                "Upgrade failed",
                Some("Run `aid upgrade --rollback` to restore a backup if one exists."),
                Some("aid doctor --check installation"),
                "rollback",
            ),
            ErrorKind::UnknownCommand => (
                "CLI_UNKNOWN_COMMAND",
                "Unknown command",
                Some("Run `aid --help`, `aid search <keyword>`, or `aid menu`."),
                None,
                "commands",
            ),
            ErrorKind::Usage => (
                "CLI_USAGE",
                "Invalid arguments",
                Some("Pass `--help` to inspect usage and supported flags."),
                None,
                "commands",
            ),
            ErrorKind::NotFound => (
                "RES_NOT_FOUND",
                "Resource not found",
                Some("Double-check the identifier or list available items."),
                None,
                "general",
            ),
            ErrorKind::Cancelled => (
                "CLI_CANCELLED",
                "Operation cancelled",
                None,
                None,
                "general",
            ),
            ErrorKind::General => {
                if lower.contains("not signed in") {
                    (
                        "AUTH_NOT_SIGNED_IN",
                        "Authentication required",
                        Some("Run `aid login` to sign in with your Ace ID account."),
                        Some("aid doctor --check auth"),
                        "authentication",
                    )
                } else if lower.contains("session is no longer valid")
                    || lower.contains("session has expired")
                    || lower.contains("another issuer")
                {
                    (
                        "AUTH_SESSION_EXPIRED",
                        "Authentication failed",
                        Some("Run `aid login` to sign in against the active issuer."),
                        Some("aid doctor --check auth"),
                        "authentication",
                    )
                } else if lower.contains("timed out") {
                    (
                        "NET_TIMEOUT",
                        "Request timed out",
                        Some("Check connectivity or increase `AIDC_REQUEST_TIMEOUT_MS`."),
                        Some("aid network diagnose"),
                        "network",
                    )
                } else if lower.contains("network request failed") {
                    (
                        "NET_REQUEST_FAILED",
                        "Network request failed",
                        Some("Verify DNS, TLS, and proxy configuration."),
                        Some("aid network diagnose"),
                        "network",
                    )
                } else if lower.contains("checksum mismatch") {
                    (
                        "UPG_CHECKSUM_MISMATCH",
                        "Checksum verification failed",
                        Some("Abort and retry from the official GitHub release."),
                        Some("aid upgrade --check"),
                        "rollback",
                    )
                } else if lower.contains("unknown command:") {
                    (
                        "CLI_UNKNOWN_COMMAND",
                        "Unknown command",
                        Some("Run `aid --help` or `aid search <keyword>`."),
                        None,
                        "commands",
                    )
                } else if lower.contains("usage:") || lower.contains("unknown flag") {
                    (
                        "CLI_USAGE",
                        "Invalid arguments",
                        None,
                        None,
                        "commands",
                    )
                } else if lower.contains("aidc_") || lower.contains("unknown profile") {
                    (
                        "CFG_INVALID",
                        "Invalid configuration",
                        Some("Run `aid config validate` to inspect invalid settings."),
                        Some("aid config validate"),
                        "configuration",
                    )
                } else {
                    ("GENERAL_ERROR", "Command failed", None, None, "general")
                }
            }
        }
    }
}

impl fmt::Display for AidError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for AidError {}

impl From<std::io::Error> for AidError {
    fn from(err: std::io::Error) -> Self {
        Self::new(err.to_string())
    }
}

impl From<serde_json::Error> for AidError {
    fn from(err: serde_json::Error) -> Self {
        Self::with_kind(ErrorKind::InvalidJson, err.to_string())
    }
}

pub type Result<T> = std::result::Result<T, AidError>;

/// Shorthand for building an `Err(AidError)` with a formatted message.
#[macro_export]
macro_rules! bail {
    ($($arg:tt)*) => {
        return Err($crate::error::AidError::new(format!($($arg)*)))
    };
}

/// Shorthand for building an `AidError` value.
#[macro_export]
macro_rules! fail {
    ($($arg:tt)*) => {
        $crate::error::AidError::new(format!($($arg)*))
    };
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn display_is_the_message() {
        let err = AidError::new("Unknown command: nope");
        assert_eq!(err.to_string(), "Unknown command: nope");
        assert_eq!(err.message(), "Unknown command: nope");
        assert_eq!(err.details().code, "CLI_UNKNOWN_COMMAND");
    }

    #[test]
    fn enriches_auth_and_timeout_errors() {
        let auth = AidError::new("Not signed in. Run `aid login` first.");
        assert_eq!(auth.details().code, "AUTH_NOT_SIGNED_IN");
        assert_eq!(
            auth.details().hint_command.as_deref(),
            Some("aid doctor --check auth")
        );
        let timeout = AidError::new("Request timed out after 0.3s.");
        assert_eq!(timeout.details().code, "NET_TIMEOUT");
        let custom = AidError::new("boom")
            .with_code("CUSTOM_1")
            .with_suggestion("Try again");
        assert_eq!(custom.details().code, "CUSTOM_1");
        assert_eq!(custom.details().suggestion.as_deref(), Some("Try again"));
    }
}
