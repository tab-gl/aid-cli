---
title: Rollback & Recovery
description: Roll back a failed standalone or package-manager CLI upgrade and recover interrupted setup runs.
sidebar_position: 10
---

# Rollback & Recovery

## Standalone Binary Rollback

During `aid upgrade`, standalone binaries are verified against `SHA256SUMS`,
staged to `.aid-upgrade-<nonce>.tmp`, and backed up to `.aid-backup-<nonce>.tmp`
before atomic replacement. Failed replacements automatically restore the backup.

To inspect or trigger rollback manually:

```bash
aid migrate status
aid upgrade --rollback          # preview available backup
aid upgrade --rollback --yes    # restore backup binary
aid --version
```

If no local backup file exists, download the previous verified binary and
`SHA256SUMS` from [GitHub Releases](https://github.com/tab-gl/aid-cli/releases),
verify with `sha256sum -c`, and replace the `aid` executable.

## Package-Manager Rollback

| Channel | Rollback command |
| --- | --- |
| curl installer | `curl -fsSL https://dl.ace-base.cc/aid/install.sh \| sh -s -- --version <previous-version>` |
| apt | `sudo apt install aid=<previous-version>` |
| Scoop | `scoop reset aid@<previous-version>` |
| Homebrew | Reinstall the previous `aid` formula version (`brew pin aid`) |

npm and Cargo distribution were removed in 2.2.0, so there is no npm or crates.io
version to roll back to.

## Interrupted `aid setup`

```bash
aid setup --recover
# Non-interactive / CI:
aid setup --recover --force
```

## Corrupt Local Files

CLI upgrades never alter `tokens.json`, profile tokens, `profiles.json`,
`projects.json`, or `.aid.json`. Run `aid config validate --json` and
`aid doctor --fix --dry-run` to inspect and safely repair local state.
