# Ace ID CLI v2.1.0 — Compatibility & Output Contracts

This document defines:
1. Existing v2.0.2 interfaces that v2.1.0 preserves.
2. Stable command, exit-code, JSON-output, and release contracts introduced in v2.1.0.

## 1. Preserved v2.0.2 Contracts

### Command surface & aliases

- Binary name: `aid` (with leading-token and npm bin aliases `ace-id` and `aidc`).
- Version flags: `version`, `-v`, `--version` print `ace-id <version>` (unless explicitly changed at release time; lazy, independent of `AIDC_ISSUER`).
- Help flags: `help`, `h`, `-h`, `--help`, or bare `aid` print help and exit `0` (lazy, independent of `AIDC_ISSUER`).
- Command chaining: `;`, `;;`, `\;` run sequentially and stop at the first non-zero exit code.
- Compatibility shorthands: `init` → `setup`, `app` → `apps`, bare `list`/`create`/`get`/`update`/`delete` → `apps <verb>` (dropping optional leading `app`).
- Existing commands and their documented flags remain unchanged: `setup`, `login`, `logout`, `whoami`, `test-auth`, `apps`, `clients`, `link`, `sync`.

### Existing `--json` schemas (insertion-order preserved)

All `--json` output is pretty-printed JSON on `stdout`. Update notices and spinners must never write to `stdout` when `--json` is passed.

| Command | JSON shape |
| --- | --- |
| `whoami --json` | `{ "name"?: string, "email"?: any, "sub"?: any }` |
| `test-auth --json` | `{ "status": "ok", "issuer": string, "client_id": string, "account": string, "subject"?: any }` |
| `apps list --json` | `Array<{ "id"?: any, "name"?: any, "description"?: any, "created_at"?: any }>` |
| `apps get <id> --json` | `{ "id"?: any, "name"?: any, "description"?: any, "created_at"?: any }` |
| `clients list --json` | `Array<{ "client_id"?: any, "name"?: any, "public"?: any, "app_id"?: any, "application_name": string, "relationship_status": string, "redirect_uri_mismatch": boolean, "redirect_uris"?: any, "scopes"?: any, "created_at"?: any }>` |
| `clients get <id> --json` | `{ "client_id"?: any, "name"?: any, "public"?: any, "app_id"?: any, "redirect_uris"?: any, "scopes"?: any, "created_at"?: any }` |

### Environment variables & on-disk files

- Existing environment variables (`AIDC_ISSUER`, `AIDC_CLIENT_ID`, `AIDC_PORT`, `AIDC_SCOPES`, `AIDC_CALLBACK_TIMEOUT_MS`, `AIDC_REFRESH_LEEWAY_MS`, `AIDC_REQUEST_TIMEOUT_MS`, `AIDC_SDK_INSTALL_TIMEOUT_MS`, `AIDC_SDK_RELEASE_BASE`, `AIDC_UPDATE_URL`, `AIDC_NO_UPDATE_CHECK`, `HTTPS_PROXY`/`https_proxy`, `HTTP_PROXY`/`http_proxy`, `NO_PROXY`/`no_proxy`, `XDG_CONFIG_HOME`, `APPDATA`, `USERPROFILE`, `HOME`, `BROWSER`, `NO_COLOR`, `TERM`, `CI`) retain their existing names and default semantics.
- Token store: `<config_dir>/aidc/tokens.json` (mode `0600`, dir `0700`, no trailing newline, unknown keys preserved) and `<config_dir>/aidc/tokens.json.lock` (persistent OS lock).
- Update cache: `<config_dir>/aidc/update-check.json`.
- Project config: `.aid.json` (mode `0600`, trailing newline, insertion order preserved) and `.aid-setup-recovery.json`.

## 2. Exit Codes & Streams (v2.1.0)

| Code | Meaning |
| ---: | --- |
| `0` | Command succeeded (for `aid doctor`: zero `error` findings; `info`/`warning` alone still exit `0`) |
| `1` | General runtime failure, or `aid doctor` reported one or more `error` findings (preserving v2.0.2 test expectations where handled failures return `1`) |
| `2` | Reserved for explicit strict-mode / usage distinctions only if opted in; **all existing v2.0.2 usage errors continue to exit `1`** for backwards compatibility |

- Primary command output and `--json` payloads go to `stdout`.
- Errors (`✗ ...`), warnings (`! ...`), spinners (v2.1.0 Batch 6), and update notices go to `stderr`.
- `stdout` and `stderr` check `IsTerminal` independently for ANSI styling; `NO_COLOR` or `TERM=dumb` disables styling on both.

## 3. New v2.1.0 Command Contracts

### `aid doctor` (Batch 2)

```text
aid doctor [--verbose] [--json] [--fix] [--offline] [--check <category>...] [--help]
```

- **Categories:** `environment`, `installation`, `auth`, `network`, `project`, `sdk`, `filesystem`, `configuration`, `updates`.
- **Read-only guarantee:** Without `--fix`, `aid doctor` makes zero filesystem mutations (does not create directories, tighten permissions, write caches, or refresh tokens).
- **Offline mode:** `--offline` skips checks that require network access (emitting `status: "skipped"` with an `info` explanation) and never sends network requests.
- **Repair safety (`--fix`):** Only runs explicitly registered, safe, reversible repairs (e.g., tightening `0700`/`0600` permissions on existing config dir/token file, removing leftover stale `*.tmp` files in the config directory, clearing a corrupt update cache). Never deletes `.aid.json`, never deletes or resets `tokens.json`, never deletes remote apps/clients, never executes remote code.
- **Secret safety:** Never emits access tokens, refresh tokens, ID tokens, client secrets, proxy credentials, or sensitive environment variable values (only presence/redacted metadata such as `https://[REDACTED]@proxy.example:8080`).

#### `aid doctor --json` schema (`schema_version: 1`)

```json
{
  "schema_version": 1,
  "cli_version": "2.1.0",
  "generated_at": "2026-12-15T10:00:00.000Z",
  "offline": false,
  "categories": ["environment", "installation", "auth"],
  "summary": {
    "total": 11,
    "passed": 8,
    "warnings": 2,
    "failed": 1,
    "skipped": 0
  },
  "checks": [
    {
      "id": "auth.token_permissions",
      "category": "auth",
      "title": "Token storage permissions",
      "status": "warning",
      "severity": "warning",
      "message": "Token file mode is 0644; expected 0600.",
      "evidence": {
        "mode": "0644",
        "expected_mode": "0600"
      },
      "remediation": "Run `aid doctor --fix` or `chmod 0600 <tokens.json>`.",
      "repairable": true,
      "repair_id": "auth.fix_token_permissions"
    }
  ],
  "repairs": [
    {
      "repair_id": "auth.fix_token_permissions",
      "check_id": "auth.token_permissions",
      "applied": true,
      "message": "Restricted token file permissions to 0600."
    }
  ]
}
```

- `status`: `"pass"` | `"warning"` | `"fail"` | `"skipped"`
- `severity`: `"info"` | `"warning"` | `"error"`
- `repairs`: present as an array (empty when `--fix` was not passed).
- `evidence`: JSON object with safe, non-secret key/value pairs (omitted or empty when none; expanded with `--verbose` in human output, always included in `--json` so CI consumers stay deterministic).

### `aid sdk` (Batch 4)

```text
aid sdk status [--json]
aid sdk install [--force]
aid sdk upgrade [--force]
aid sdk repair
```

- `aid sdk status --json`: `{ "schema_version": 1, "project_type": string, "sdk": string, "sdk_mode": "build"|"manual"|"android", "package_manager"?: string, "declared_version"?: string, "installed_version"?: string, "compatible"?: boolean, "artifact_path"?: string, "artifact_verified"?: boolean, "issues": string[] }`.

### `aid config` (Batch 5)

```text
aid config show [--json]
aid config validate [--json]
aid config path [--json]
```

- `show` / `validate` never print raw credentials from proxy URLs or secrets.
- `show --json`: `{ "schema_version": 1, "values": { ... }, "sources": { "<key>": "default"|"env" }, "paths": { "config_dir": string, "tokens_file": string, "update_cache": string } }`.
- `validate --json`: `{ "schema_version": 1, "valid": boolean, "errors": Array<{ "key": string, "message": string }>, "warnings": Array<{ "key": string, "message": string }> }`.

### `aid cache` (Batch 5)

```text
aid cache status [--json]
aid cache clean [--update] [--all] [--json]
```

- Operates strictly on supported cache files (currently `update-check.json` and leftover `*.tmp` files in `<config_dir>/aidc`). Never removes `tokens.json`, `tokens.json.lock`, or `.aid.json`.

### `aid upgrade` (Batch 5)

```text
aid upgrade [--check] [--version <x.y.z>] [--yes] [--json]
```

- Detects installation source (`npm`, `cargo`, `homebrew`, `scoop`, `standalone`, `unknown`).
- Delegates package-managed installs to the corresponding package manager command (or prints instructions in `--check` / non-interactive mode without `--yes`).
- Standalone updates fetch release checksums (`SHA256SUMS`), verify the SHA-256 of the downloaded binary, replace atomically via `storage::replace_file`, and roll back on failure.

### `aid completions` (Batch 5)

```text
aid completions <bash|zsh|fish|powershell>
```

- Emits the completion script to `stdout` covering all top-level commands, subcommands, aliases, and documented flags. Never touches the network or config files.

### Uniform `--json` and `--help` additions (Batch 5)

- Every command and subcommand accepts `--help` / `-h` and exits `0`.
- All new commands support `--json` where applicable; `sync --json` (including `--dry-run --json`) is added in Batch 4/5 without altering default text output.

## 4. Release & Publishing Contract (GitHub, npm, Cargo)

| Trigger | Workflow | GitHub Release | npm (`@tab-gl/aid-cli`) | Cargo (crates.io) |
| --- | --- | --- | --- | --- |
| PR / push to `master` / `workflow_dispatch` | `rust-v2.yml` | None | None (`npm pack --dry-run` only) | None (`cargo publish --dry-run` only) |
| Tag `vX.Y.Z-rc.N` | `release-candidate.yml` | `prerelease: true`, binaries + `SHA256SUMS` | `npm publish --access public --tag next` | `cargo publish --locked` (semver prerelease) |
| Tag `vX.Y.Z` (stable) | `release-stable.yml` | `prerelease: false`, binaries + `SHA256SUMS` | `npm publish --access public --tag latest` | `cargo publish --locked` (stable release) |

Pre-publication gates (all required before any publish job runs):
1. Git tag version, `rust/Cargo.toml` version, and npm `package.json` version match identically.
2. `cargo fmt --check`, `cargo clippy --all-targets --all-features -- -D warnings`, `cargo test --all-features --locked`, `cargo build --release --locked`, dependency audit, and MSRV check pass.
3. All expected release target binaries compile, pass native smoke tests where runnable (and ELF checks for cross-compiled Android targets), and have matching `SHA256SUMS`.
4. npm package contains every expected platform binary with executable permissions where applicable (`npm pack` verification).
5. `cargo package --locked` / `cargo publish --dry-run` succeeds.
6. Least-privilege workflow permissions (`contents: read` at top level; `contents: write` only on the GitHub release job).
