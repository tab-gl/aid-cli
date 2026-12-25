---
title: Command Reference
description: Complete categorized reference for Ace ID CLI v2.2.2 commands, global flags, and JSON contracts.
sidebar_position: 4
---

# Command Reference

Canonical binary: `aid` (aliases: `ace-id`, `aidc`). Every command and
subcommand accepts `--help` / `-h`.

## Global Flags

| Flag | Description |
| --- | --- |
| `-q, --quiet` | Suppress informational output and update notices |
| `--verbose` | Show detailed evidence and documentation URLs on errors |
| `--no-interactive` | Disable prompts and interactive menus (also `--non-interactive`) |
| `--ascii` | Use ASCII-only status indicators and table borders |
| `--screen-reader` | Plain, unstyled, screen-reader-friendly output (implies `--ascii`) |
| `--profile <name>` | Override the active configuration profile for one invocation |
| `-v, --version` | Print `ace-id 2.2.2` |
| `-h, --help` | Print command help |

Pass `--` to stop global flag parsing for remaining positional arguments.

Environment variables: `NO_COLOR`, `TERM=dumb`, `AIDC_PROFILE`,
`AIDC_ERROR_FORMAT=json`, `AIDC_NO_UPDATE_CHECK`.

## Authentication

| Command | Summary |
| --- | --- |
| `aid login` | Sign in using browser OAuth 2.0 + PKCE |
| `aid logout` | Delete saved session tokens for the active profile |
| `aid whoami [--json]` | Show the currently signed-in account |
| `aid test-auth [--json]` | Verify that the active session is accepted by the issuer |

## Projects

| Command | Summary |
| --- | --- |
| `aid setup [--interactive] [--name <n>] [--redirect <uri>] [--scope <s>] [--force] [--recover]` | Detect, configure, and link a project (alias: `init`) |
| `aid link <app_id> [--client <client_id>] [--force]` | Link an existing application to the current folder |
| `aid sync [<app_id>] [--dry-run] [--json]` | Preview or reconcile `.aid.json` with remote metadata |
| `aid project list [--json]` | List registered projects and link health |
| `aid project current [--json]` | Show the current-directory or active registered project |
| `aid project switch <name\|path> [--print-path] [--force] [--json]` | Validate and switch the active project |
| `aid project add [path] [--name <name>] [--json]` | Register a folder containing `.aid.json` |
| `aid project remove <name\|path> [--json]` | Remove a project from the local registry |
| `aid project prune [--dry-run] [--json]` | Remove stale/missing registry entries |
| `aid apps <list\|create\|get\|update\|delete>` | Manage Ace ID applications (alias: `app`) |

## SDK Management

| Command | Summary |
| --- | --- |
| `aid sdk status [--json]` | Inspect detected SDK, version compatibility, pin, legacy status, and checksums |
| `aid sdk install [<version>] [--force]` | Install the project SDK (optionally at an exact version) |
| `aid sdk pin <version> [--json]` | Record `sdk_pin` in `.aid.json` |
| `aid sdk unpin [--json]` | Remove `sdk_pin` from `.aid.json` |
| `aid sdk upgrade [--force]` | Upgrade the project SDK (alias: `update`; respects `sdk_pin` unless `--force`) |
| `aid sdk repair` | Restore a missing, mismatched, or corrupted SDK installation |

## API Clients

| Command | Summary |
| --- | --- |
| `aid clients list [--search <q>] [--limit <n>] [--json]` | List OAuth clients |
| `aid clients create --name <n> --redirect <uri> [--public]` | Create an OAuth client |
| `aid clients get <client_id> [--json]` | Inspect one OAuth client |
| `aid clients delete <client_id>` | Delete an OAuth client |
| `aid clients rotate-secret <client_id>` | Rotate a client secret |

## Configuration

| Command | Summary |
| --- | --- |
| `aid config show [--json]` | Show effective config, active profile, sources, and redacted proxy settings |
| `aid config validate [--json]` | Validate env vars, `profiles.json`, proxy URLs, and `.aid.json` |
| `aid config path [--json]` | Print configuration directory and file paths |
| `aid config profile <list\|current\|show\|create\|use\|delete>` | Manage named profiles and isolated token files |
| `aid completions <bash\|zsh\|fish\|powershell>` | Generate shell completion scripts |
| `aid suggest [tokens...] [--json]` | Print context-aware completion suggestions |

## Diagnostics

| Command | Summary |
| --- | --- |
| `aid doctor [--offline] [--json] [--verbose] [--fix] [--dry-run] [--yes] [--report] [--check <cat>]` | Run 9-category health checks, preview repairs, or emit Markdown reports |
| `aid network diagnose [--host <url>] [--timeout <ms>] [--json]` | Check URL, redacted proxy, DNS, TCP, TLS/discovery, and `/me` reachability |

## Maintenance & Discovery

| Command | Summary |
| --- | --- |
| `aid upgrade [--check] [--channel stable\|next] [--version <x.y.z>] [--rollback] [--yes] [--offline] [--json]` | Check for, install, or roll back CLI releases |
| `aid migrate [status\|apply] [--dry-run] [--yes] [--json]` | Inspect and migrate legacy `ace-id-cli` / `ace-id-sdk` state |
| `aid cache status [--json]` | Show cached update metadata and temp files |
| `aid cache clean [--update] [--all] [--dry-run] [--json]` | Clean cached files without touching tokens or `.aid.json` |
| `aid menu` | Open the categorized command menu / interactive dashboard |
| `aid search <keyword> [--json]` | Search commands, keywords, and workflow examples |
| `aid examples [topic] [--json]` | Display categorized, copy-ready workflow examples |

## JSON & Error Contracts

- Every `--json` response includes `"schema_version": 1` and emits zero ANSI
  escape codes.
- Exit code `0` indicates success; `1` indicates failure.
- Set `AIDC_ERROR_FORMAT=json` to receive structured errors on stderr:

```json
{
  "schema_version": 1,
  "error": {
    "code": "CLI_UNKNOWN_COMMAND",
    "title": "Unknown command",
    "message": "Unknown command: doctr",
    "suggestion": "Did you mean `aid doctor`?",
    "hint_command": "aid doctor --help",
    "doc_url": "https://docs.ace-base.cc/cli/troubleshooting#unknown-command"
  }
}
```
