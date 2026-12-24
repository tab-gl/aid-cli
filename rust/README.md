# Ace ID CLI v2 (Rust) — reference implementation & parity oracle

> **Role of this directory (post Zig-shell pivot):** `rust/` is the frozen
> reference implementation and the parity oracle for the now-primary Zig CLI
> in [`shell/`](../shell). It is **not released and not packaged** — no
> crates.io, no npm, no binaries from this tree. Users install the compiled
> `aid` binaries (see the root [README](../README.md)); maintainers keep this
> tree for regression checking: `tools/parity/run_parity.py` compares the
> Rust binary's behaviour against the Zig binary's, byte for byte.
>
> **Removal criteria (owner decision, all three required):** real
> Rust-vs-Zig parity is green in CI, the migration is complete
> (channels serving the Zig binary), and this tree is no longer needed for
> regression checks. Do **not** delete it early: the reference
> implementation is what stops a regression from being promoted to a
> feature.
>
> The `aid-core` library (`crates/aid-core`) remains a live build dependency:
> the Zig shell links it as a staticlib over the C ABI. Only the Rust
> *binary* crate (`crates/aid-cli`) is superseded, and only after parity.

A complete Rust implementation of the Ace ID CLI. It is a separate, independently
releasable program from the Node.js v1 CLI: same commands, same configuration
files, same OAuth flow, no Node.js runtime.

- **Binary:** `aid` (the `ace-id` and `aidc` aliases are accepted as a leading
  argument, exactly like v1).
- **Location:** all code lives in `rust/` on `master`. The Node.js v1 CLI was
  discontinued and its source removed.
- **Version:** `ace-id 2.1.0`.

## Install

### macOS (Homebrew)

```sh
brew tap tab-gl/tap
brew install aid
```

### Windows (Scoop)

```powershell
scoop bucket add tab-gl https://github.com/tab-gl/scoop-bucket
scoop install aid
```

### npm

```sh
npm install -g @tab-gl/aid-cli
```

To install a release candidate:

```sh
npm install -g @tab-gl/aid-cli@next
```

### Cargo

```sh
cargo install aid-cli --locked
```

Bundles the binaries for Linux, macOS, Windows and Android (Termux) in the npm
package.

### Prebuilt binary

Download the binary for your platform from the v2 GitHub Releases page, verify it
against `SHA256SUMS`, and put `aid` on your `PATH`.

#### Linux x86_64 example

```sh
mkdir -p "$HOME/.local/bin"
curl -fLO https://github.com/tab-gl/aid-cli/releases/download/v2.1.0/aid-x86_64-unknown-linux-gnu
curl -fLO https://github.com/tab-gl/aid-cli/releases/download/v2.1.0/SHA256SUMS
sha256sum -c SHA256SUMS --ignore-missing
install -m 0755 aid-x86_64-unknown-linux-gnu "$HOME/.local/bin/aid"
export PATH="$HOME/.local/bin:$PATH"
aid --version
```

#### Windows (PowerShell)

Download `aid-x86_64-pc-windows-msvc.exe` (or `aid-aarch64-pc-windows-msvc.exe`
for Windows on ARM64) and `SHA256SUMS` from the release. Verify the checksum
with `Get-FileHash`, then place the binary on your `PATH` and rename it to
`aid.exe`.

#### macOS

Download the matching binary:
- Apple Silicon: `aid-aarch64-apple-darwin`
- Intel: `aid-x86_64-apple-darwin`

Verify the checksum, then install it to a directory on your `PATH`, for example
`/usr/local/bin/aid` (or `$HOME/.local/bin/aid`).

#### Android (Termux)

The Android builds are command-line ELF binaries for **Termux**, not APKs.
Install Termux, then run:

```sh
pkg update
pkg install curl coreutils
curl -fL https://github.com/tab-gl/aid-cli/releases/download/v2.1.0/aid-aarch64-linux-android -o "$PREFIX/bin/aid"
chmod 755 "$PREFIX/bin/aid"
aid --version
```

The ARM64 build is for most modern Android phones. Other Android release assets
are available for `armv7-linux-androideabi` and `x86_64-linux-android`.
The Android binaries are cross-compiled with the Android NDK; they must still be
tested on physical devices for OAuth browser hand-off and filesystem behavior.

### From source

```sh
git clone https://github.com/tab-gl/aid-cli.git
cd aid-cli/rust

cargo build --release

mkdir -p "$HOME/.local/bin"
install -m 0755 target/release/aid "$HOME/.local/bin/aid"
export PATH="$HOME/.local/bin:$PATH"

aid --version
```

Requires a stable Rust toolchain (1.88 or newer). No Node.js is needed at build or
run time.

### Supported platforms

| Platform / target | Build and CI status |
| --- | --- |
| `x86_64-unknown-linux-gnu` | Built, full test suite, and smoke-tested natively |
| `aarch64-unknown-linux-gnu` | Built, core test suite, and smoke-tested natively on ARM64 Linux |
| `armv7-unknown-linux-gnueabihf` | Cross-compiled; ELF-checked in CI |
| `x86_64-pc-windows-msvc` | Built, full test suite, and smoke-tested natively on Windows |
| `aarch64-pc-windows-msvc` | Built, core test suite, and smoke-tested natively on Windows ARM64 |
| `aarch64-apple-darwin` | Built, full test suite, and smoke-tested natively on Apple Silicon |
| `x86_64-apple-darwin` | Built, full test suite, and smoke-tested natively on Intel macOS |
| `aarch64-linux-android` | Cross-compiled with Android NDK; ELF-checked in CI (device testing pending) |
| `armv7-linux-androideabi` | Cross-compiled with Android NDK; ELF-checked in CI (device testing pending) |
| `x86_64-linux-android` | Cross-compiled with Android NDK; ELF-checked in CI (emulator testing pending) |

A green native CI smoke test means the binary compiled and executed
(`--version`, `--help`, `logout`) on that platform. Android binaries are
cross-compiled and inspected as ELF files in CI, but are not executed on a
physical Android device by GitHub Actions. OAuth browser hand-off, file permissions
and device-specific behavior must be verified on-device. The Windows builds run
native unit and integration tests (including `LockFileEx`, `APPDATA`, and process
timeout handling) and smoke tests in CI.

## Quick start

```sh
aid login          # OAuth 2.0 Authorization Code + PKCE (S256) in your browser
aid setup          # create the app + OAuth client, install the SDK, write .aid.json
aid whoami         # confirm the session works
aid sync --dry-run # preview metadata changes for this folder
```

`aid setup` is deliberately fast and non-interactive by default. Use
`aid setup --interactive` for the guided wizard (requires a TTY).

## Command reference

Full details: [`docs/COMMANDS.md`](docs/COMMANDS.md).

```text
aid setup [--interactive] [--name <name>] [--redirect <uri>] [--scope <s>...] [--force] [--recover]
aid login
aid logout
aid whoami [--json]
aid test-auth [--json]
aid doctor [--verbose] [--json] [--offline] [--fix] [--check <category>]
aid sdk <status|install|upgrade|repair> [options]
aid config <show|validate|path> [--json]
aid cache <status|clean> [options]
aid upgrade [--check] [--version <x.y.z>] [--yes] [--offline] [--json]
aid completions <bash|zsh|fish|powershell>
aid apps list [--search <text>] [--limit <n>] [--json]
aid apps create --name <name> [--description <text>]
aid apps get <id> [--json]
aid apps update <id> [--name <name>] [--description <text>]
aid apps delete <id> [<id> ...]
aid clients list [--search <text>] [--limit <n>] [--json]
aid clients create --name <name> --redirect <uri> [--redirect <uri>...] [--scope <s>...] [--id <id>] [--public]
aid clients get <client_id> [--json]
aid clients delete <client_id>
aid clients rotate-secret <client_id>
aid link <app_id> [--client <client_id>] [--force]
aid sync [<app_id>] [--dry-run] [--json]
aid version
aid help
```

Compatibility aliases: `init` → `setup`, `app` → `apps`, and the bare
`list` / `create` / `get` / `update` / `delete` shorthands that imply `apps`.
Commands can be chained with `;` (`aid login \; aid apps list`); the chain stops
at the first failure.

## Authentication

OIDC Authorization Code flow with PKCE (S256), a loopback redirect on
`http://127.0.0.1:7357/callback`, state validation and single-use callbacks.
Tokens are stored in the same place and format as v1, so an existing v1 session
keeps working. See [`docs/AUTHENTICATION.md`](docs/AUTHENTICATION.md).

## Configuration

Environment variables (`AIDC_ISSUER`, `AIDC_CLIENT_ID`, `AIDC_PORT`,
`AIDC_SCOPES`, `AIDC_CALLBACK_TIMEOUT_MS`, `AIDC_REFRESH_LEEWAY_MS`,
`AIDC_REQUEST_TIMEOUT_MS`, `BROWSER`, `NO_COLOR`) behave exactly as in v1.
v2 additionally honours `HTTPS_PROXY`/`HTTP_PROXY`/`NO_PROXY` (v1 does not) and
accepts `AIDC_SDK_RELEASE_BASE` to install the Android SDK from a mirror.
See [`docs/CONFIGURATION.md`](docs/CONFIGURATION.md).

### Update notices

When a newer release exists, `aid` prints one line to stderr after a successful
command. It checks GitHub at most once every 24 hours and caches the result in
`aidc/update-check.json` in the configuration directory. Nothing is downloaded or
installed. The check is skipped when stderr is not a terminal, with `--json`,
when `CI` is set, or when `AIDC_NO_UPDATE_CHECK` is set. See
[CONFIGURATION](docs/CONFIGURATION.md).

## Migrating from v1

v1 is discontinued and its npm package `ace-id` was unpublished. v2 reads and writes
the same `tokens.json` and `.aid.json`, so existing sessions keep working. See
[`docs/MIGRATION.md`](docs/MIGRATION.md).

## Verified behaviour

`rust/REVIEW.md` records the verification done while v1 still existed (the v1
comparison tooling has since been removed): 81 differential cases (byte-identical output, request traces and config
files), 12 v1⇄v2 interoperability checks including a simultaneous refresh race,
live SDK download and `npm install`, and a fresh install/uninstall run.

## Feature parity

Every v1 command, flag, alias, file format and message is ported. The
line-by-line matrix — with the test that covers each row — is in
[`PARITY.md`](PARITY.md). The v1 audit (including the bugs found and deliberately
not reproduced) is in [`AUDIT.md`](AUDIT.md).

## Development

```sh
cd rust
cargo fmt --check
cargo clippy --all-targets --all-features -- -D warnings
cargo test
cargo build --release
```

See [`docs/DEVELOPMENT.md`](docs/DEVELOPMENT.md) for the module layout, test
strategy and contribution rules.

## Security

Security notes and the threat model: [`docs/SECURITY.md`](docs/SECURITY.md).
Please report vulnerabilities privately rather than in a public issue.

## Troubleshooting

[`docs/TROUBLESHOOTING.md`](docs/TROUBLESHOOTING.md).

## Changelog

[`CHANGELOG.md`](../CHANGELOG.md).

## License

MIT — see [`LICENSE`](LICENSE).
