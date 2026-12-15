# Plugin Architecture (P2 Design Proposal)

> **Status:** Design only. **No plugin runtime is shipped in Ace ID CLI v2.1.0.** This document records the proposed design so future v2.2+ work can follow a single security-reviewed contract.

## Goals

1. Let teams add domain-specific subcommands (for example `aid deploy` or `aid audit`) without forking `aid-cli` or increasing the core static binary size.
2. Preserve `aid-cli`'s strict security boundary: plugins never receive raw `tokens.json`, `refresh_token`, or environment secrets automatically.
3. Keep startup latency of built-in commands at zero overhead when no plugin is invoked.

## Discovery Model (Out-of-Process Executables)

Rather than dynamic libraries (`dlopen`) or an embedded scripting runtime, follow the `git`/`kubectl` convention of isolated child executables:

- **Naming:** `aid-<name>` (or `aid-<name>.exe` on Windows), where `<name>` matches `^[a-z][a-z0-9-]{0,31}$`.
- **Built-in precedence:** Built-in commands and documented aliases (`init`, `app`, `list`, `create`, `get`, `update`, `delete`) always win and cannot be shadowed by a plugin.
- **Explicit allowlist:** A plugin is only discovered from `<config_dir>/aidc/plugins/` (or an explicit `AIDC_PLUGIN_PATH` opt-in directory owned by the current user with non-group/world-writable permissions on Unix). Scanning all of `PATH` by default is rejected to avoid accidental execution of untrusted binaries in shared directories.
- **No implicit execution:** `--help`, `completions`, and `aid doctor` inspect filenames/manifests without executing plugin binaries.

## Execution & Security Contract

- **Environment scrubbing:** Pass standard runtime variables (`PATH`, `HOME`/`USERPROFILE`, `NO_COLOR`, `TERM`, proxy settings) plus `AIDC_CLI_VERSION`, `AIDC_ISSUER`, and `AIDC_PROJECT_CONFIG` (if `.aid.json` exists). Never inject `access_token`, `refresh_token`, `id_token`, or `client_secret` via env vars or argv.
- **Scoped delegation (optional future phase):** If a plugin needs authenticated API access, it should request a short-lived, scope-narrowed token through a local IPC channel or call an `aid` helper after user opt-in declared in a plugin manifest (`plugin.json`).
- **Symlink & permission checks:** Reject symlinked plugin binaries that escape the plugins directory, and refuse plugins that are group- or world-writable on Unix.
- **Exit codes & stdio:** Inherit `stdin`/`stdout`/`stderr` directly and propagate the child's exit code.

## Non-Goals for v2.2 Initial Cut

- In-process Rust ABI / `cdylib` plugins (breaks Rust ABI stability across toolchain upgrades).
- Embedded WASM/JS runtimes (unnecessary binary-size and dependency-surface growth).
- Built-in remote plugin marketplace or auto-downloader without pinned SHA-256 verification.

## Open Questions Before Implementation

1. Should `aid plugin list/verify` read an optional `aid-plugin.json` manifest for descriptions and pinned SHA-256 digests?
2. Should `aid doctor` include a `plugins` check warning about stale or overly permissive plugin binaries?
