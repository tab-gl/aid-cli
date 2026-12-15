# Rollback & Recovery Guide

This guide covers recovering from a failed or unwanted `aid` CLI upgrade,
interrupted setup, or corrupted local configuration.

## 1. Standalone Binary Rollback

Before replacing the running `aid` executable, `aid upgrade` downloads
`SHA256SUMS`, verifies the SHA-256 digest of the downloaded binary, stages it
to `.aid-upgrade-<nonce>.tmp`, and copies the current binary to a sibling
`.aid-backup-<nonce>.tmp`.

If replacement fails partway through, `aid` automatically restores the backup.
If a `.aid-backup-*.tmp` file remains after an interrupted upgrade or you want
to restore the previous binary explicitly:

```bash
# Inspect leftover backup/staging artifacts
aid migrate status

# Preview the newest backup next to the running binary
aid upgrade --rollback

# Restore the newest backup binary
aid upgrade --rollback --yes
aid --version
```

If no `.aid-backup-*.tmp` file is present, download the previous verified binary
directly from [GitHub Releases](https://github.com/tab-gl/aid-cli/releases) and
verify its `SHA256SUMS` digest:

```bash
VERSION=2.0.2
ASSET=aid-x86_64-unknown-linux-gnu
curl -fLO "https://github.com/tab-gl/aid-cli/releases/download/v${VERSION}/${ASSET}"
curl -fLO "https://github.com/tab-gl/aid-cli/releases/download/v${VERSION}/SHA256SUMS"
grep "  ${ASSET}$" SHA256SUMS | sha256sum -c -
chmod +x "${ASSET}"
mv "${ASSET}" "$(command -v aid)"
```

## 2. Package-Manager Rollback

`aid upgrade --rollback` detects package-manager installs and prints the owning
manager's exact command:

| Install method | Rollback command |
| --- | --- |
| npm (`@tab-gl/aid-cli`) | `npm install -g @tab-gl/aid-cli@<previous-version>` |
| Cargo (`aid-cli`) | `cargo install aid-cli --locked --version <previous-version> --force` |
| Scoop | `scoop reset aid@<previous-version>` |
| Homebrew | Reinstall the previous `aid` formula commit/version (`brew pin aid` to hold) |

## 3. Session & Configuration Safety

- CLI upgrades never modify `tokens.json`, named profile tokens
  (`profiles/<name>/tokens.json`), `profiles.json`, `projects.json`, or
  `.aid.json`.
- If a file becomes corrupted, inspect it with:

```bash
aid config validate --json
aid doctor --offline --json
```

- Preview and apply safe local repairs (permissions, stray `*.tmp` files,
  corrupt `update-check.json`):

```bash
aid doctor --fix --dry-run
aid doctor --fix
```

## 4. Interrupted `aid setup`

If `aid setup` is interrupted after creating remote resources, inspect and clean
up the recovery journal:

```bash
aid setup --recover
# In CI / non-interactive shells:
aid setup --recover --force
```
