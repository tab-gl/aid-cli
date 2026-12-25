---
title: Ace ID CLI
description: Fast, zero-runtime CLI for managing Ace ID authentication, projects, OAuth clients, and SDKs.
sidebar_position: 1
---

# Ace ID CLI (`v2.2.2`)

`aid` (also installed under the compatibility aliases `ace-id` and `aidc`) is a
static command-line binary for the Ace Identity Console — a Zig shell over the
Rust `aid-core` library. It runs with no Node.js runtime dependency, starts in
under a millisecond for local commands, and preserves full scripting
compatibility.

## Key Capabilities

- **Authentication:** Browser OAuth 2.0 + PKCE (`aid login`), automatic token
  refresh, `aid whoami`, `aid test-auth`, and `aid logout`.
- **Projects & Setup:** Guided interactive setup wizard with `back`/`cancel`
  navigation (`aid setup --interactive`), deterministic non-interactive CI setup
  (`aid setup`), `aid link`, `aid sync`, and the multi-project registry
  (`aid project`).
- **SDK Management:** Uses the renamed **`ace-id`** JavaScript/TypeScript SDK
  package and supports exact-version installs and per-project pinning
  (`aid sdk status|install|pin|unpin|upgrade|repair`), plus SHA-256-verified
  Android `.aar` installs.
- **Named Profiles:** Isolated credentials and environment overrides via
  `aid config profile`, `AIDC_PROFILE`, or `--profile <name>`.
- **Diagnostics & Recovery:** Read-only `aid doctor` with `--fix --dry-run`
  repair previews and secret-safe `--report` output, `aid network diagnose`,
  `aid migrate` for legacy `ace-id-cli` / `ace-id-sdk` transitions, and
  `aid upgrade --rollback`.
- **Discovery & Accessibility:** Interactive TTY dashboard on bare `aid`,
  `aid menu`, `aid search`, `aid examples`, `aid suggest`, plus `--quiet`,
  `--verbose`, `--no-interactive`, `--ascii`, `--screen-reader`, `NO_COLOR`, and
  `TERM=dumb`.

## Quick Links

- [Installation](./installation.md)
- [Getting Started](./getting-started.md)
- [Command Reference](./commands.md)
- [Profiles & Projects](./profiles-and-projects.md)
- [SDK Management](./sdk.md)
- [Migration Guide](./migration.md)
- [Troubleshooting](./troubleshooting.md)
- [Rollback & Recovery](./rollback.md)
