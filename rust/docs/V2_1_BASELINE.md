# Ace ID CLI v2.1.0 — Architecture Audit & Baseline (Batch 1)

- **Baseline commit:** `36927928e694979e8bc8eb6b3956bfe2e50882e7` (`master`)
- **Starting version:** `2.0.2` (Rust crate `ace-id-cli`, npm package `ace-id-cli`)
- **Target version:** `2.1.0` (via `v2.1.0-rc.1` → `v2.1.0-rc.2` → optional `rc.3` → `v2.1.0`)
- **Working branch:** `arena/788e3254-aid-cli` (session branch; all commits stay on this branch rather than creating a separate branch)
- **Audit date:** 2026-12-15

## 1. Codebase Inventory

- **Rust source (`rust/src/`):** 41 files, 9,658 lines (including inline unit tests). Zero async runtime, zero CLI framework (`cli/args.rs` is a custom strict parser).
- **Rust integration tests (`rust/tests/`):** 12 files, 3,435 lines.
- **Test count (`#[test]` attributes):** 156 unit tests (6 Unix-only, 3 Windows-only) + 105 integration tests (3 Unix-only functions + `sdk_install.rs` Unix-only file) = **261 total**.
- **npm wrapper (`npm/ace-id-cli/`):** thin Node.js launcher (`bin/aid.js`, 24 lines) mapping `process.platform`/`process.arch` to bundled native binaries (`linux`, `darwin`, `win32`, `android`) for `aid`, `ace-id`, and `aidc`.
- **CI/CD (`.github/workflows/rust-v2.yml`):** single 340-line workflow handling validation, native/cross builds, GitHub release, and npm publish. No Cargo/crates.io publish job yet.

### Module summary

| Area | Files | Responsibility |
| --- | --- | --- |
| Entry | `main.rs`, `lib.rs` | `SIGPIPE` reset (Unix), delegates to `cli::run` |
| CLI | `cli/{mod,args}.rs`, `cli/commands/*.rs` (11 modules) | Chaining (`;`, `;;`, `\;`), aliases, arg parsing, 9 commands (`setup`, `login`, `logout`, `whoami`, `test-auth`, `apps`, `clients`, `link`, `sync`) |
| Auth | `auth/{pkce,oauth,token,refresh}.rs` | PKCE S256, loopback callback server, browser launch, token store, `flock`/`LockFileEx` locking, refresh coordination |
| API & HTTP | `api/{client,url,errors}.rs`, `http.rs` | Issuer-pinned URL resolution, `ureq` wrapper (manual redirects, proxy, `NO_PROXY`, body cap), error sanitization |
| Config | `config/{mod,paths,project_config,storage}.rs` | Env resolution, XDG/`APPDATA` paths, lexical/canonical containment, `.aid.json` & recovery journal, atomic writes |
| Project & SDK | `project/detect.rs`, `sdk/{install,verify}.rs` | CWD-only framework/PM detection, bounded JS PM subprocess execution, pinned Android `.aar` download & SHA-256 verification |
| Terminal | `terminal/{output,prompts,spinner}.rs` | Monochrome truecolor palette (green/red accents only), width/wrap/table/fields, banner, TTY prompts, spinner |
| Shared | `error.rs`, `util.rs`, `update.rs` | `AidError`, timestamps/base64url/hex/constant-time eq, daily cached GitHub release notice |

### Unit & integration test inventory

- **Unit (156):** `http` (15), `auth::token` (11), `terminal::output` (10), `api::errors` (9), `project::detect` (9), `sdk::install` (9), `cli::args` (8), `update` (8), `cli` (7), `cli::commands::setup` (6), `config` (6), `config::storage` (6), `api::url` (5), `auth::oauth` (5), `cli::commands::apps` (5), `cli::commands::clients` (5), `auth::pkce` (4), `cli::commands::list_options` (4), `cli::commands::sync` (4), `config::paths` (4), `config::project_config` (4), `util` (4), `sdk::verify` (3), `api::client` (1), `auth::refresh` (1), `error` (1), `terminal::prompts` (1), `terminal::spinner` (1).
- **Integration (105):** `resilience` (22), `api_commands` (20), `security` (14), `setup_flow` (13), `cli_surface` (11), `auth_flow` (10), `multiprocess_auth` (7), `update_notice` (4), `oauth_callback` (2), `proxy` (1), `sdk_install` (1).

## 2. v2.0.2 Baseline Metrics

### Release binary sizes (from GitHub release `v2.0.2`, published 2026-11-30)

Release profile: `opt-level = "z"`, `lto = true`, `codegen-units = 1`, `panic = "abort"`, `strip = true`.

| Target | Asset | Bytes | MiB |
| --- | --- | ---: | ---: |
| `x86_64-unknown-linux-gnu` | `aid-x86_64-unknown-linux-gnu` | 2,022,616 | 1.93 |
| `aarch64-unknown-linux-gnu` | `aid-aarch64-unknown-linux-gnu` | 1,774,544 | 1.69 |
| `armv7-unknown-linux-gnueabihf` | `aid-armv7-unknown-linux-gnueabihf` | 1,510,656 | 1.44 |
| `x86_64-pc-windows-msvc` | `aid-x86_64-pc-windows-msvc.exe` | 1,713,664 | 1.63 |
| `aarch64-apple-darwin` | `aid-aarch64-apple-darwin` | 1,536,656 | 1.47 |
| `x86_64-apple-darwin` | `aid-x86_64-apple-darwin` | 1,743,600 | 1.66 |
| `aarch64-linux-android` | `aid-aarch64-linux-android` | 1,730,840 | 1.65 |
| `armv7-linux-androideabi` | `aid-armv7-linux-androideabi` | 1,140,828 | 1.09 |
| `x86_64-linux-android` | `aid-x86_64-linux-android` | 2,005,600 | 1.91 |
| **Total (9 bundled binaries)** | | **15,179,004** | **14.48** |

### CI runtime baseline (run `46393998467`, tag `v2.0.2`)

- `validate` (fmt + clippy + test + release build, `ubuntu-latest`): 52 s
- Native builds: Linux x64 50 s, Linux arm64 46 s, Windows x64 1 m 1 s, macOS arm64 1 m 22 s, macOS x64 2 m 18 s
- Cross builds: Linux armv7 47 s, Android arm64/armv7/x64 54–55 s each
- Publish jobs: npm 11 s, GitHub release 13 s

### Pending runtime baseline measurements (environment constraint)

The development sandbox has no local `rustc`/`cargo` toolchain and allows outbound connections only to `github.com`, `codeload.github.com`, `api.github.com`, `registry.npmjs.org`, `pypi.org`, and `files.pythonhosted.org` (so `crates.io`, `static.rust-lang.org`, and `release-assets.githubusercontent.com` are unreachable locally). Consequently:

- Cold/warm startup latency, peak RSS memory, live `cargo audit`, and MSRV compilation checks are **not yet measured** locally and will be recorded on GitHub Actions once the updated CI workflow runs on `arena/788e3254-aid-cli` (with `v2.0.2` binary downloaded directly in CI for apples-to-apples comparison in Batch 6).
- All Rust compilation, formatting, linting, tests, and lockfile updates must run in GitHub Actions (note: raw log downloads from `results-receiver.actions.githubusercontent.com` are blocked in this sandbox, while `api.github.com` check-runs, job steps, and workflow annotations are accessible, so CI should emit concise annotations/summaries on failure).

## 3. Dependencies, Security Advisories & MSRV

- **Direct dependencies (8):** `serde 1`, `serde_json 1` (`preserve_order`), `sha2 0.10`, `getrandom 0.2`, `ureq 2.12` (`tls`, `json`, no default features), `url 2`, `terminal_size 0.4`, `libc 0.2` (Unix only).
- **Locked packages (`rust/Cargo.lock`):** 90 entries (including the root crate).
- **`webpki-roots`:** Both `0.26.11` and `1.0.12` appear in `Cargo.lock`, but `0.26.11` is a compatibility re-export shim depending on `1.0.12` (not two duplicate root-certificate bundles).
- **`windows-sys`:** Two major versions locked (`0.52.0` and `0.61.2`).
- **Known lockfile advisories / yanks (as of 2026-12-15; confirm with `cargo audit` / `cargo deny` in CI):**
  - `serde_json 1.0.154` is affected by `RUSTSEC-2026-0649` (`RawValue` map deserialization), `RUSTSEC-2026-0650` (stack overflow parsing `Value` via `RawValue` when `raw_value` feature is enabled), and `RUSTSEC-2026-0659` (non-UTF-8 error message on bool map key). Patched in `>=1.0.157`. (`aid-cli` does not enable `raw_value`, reducing exposure to `-0649`/`-0650`, but `-0659` and `cargo audit` require upgrading.)
  - `serde`, `serde_core`, and `serde_derive` are locked at `1.0.229`, which was yanked on crates.io in favor of `1.0.230+`.
  - Already patched in `Cargo.lock`: `rustls 0.23.46`, `rustls-webpki 0.103.16` (`RUSTSEC-2026-0382`), `webpki-roots 1.0.12` (`RUSTSEC-2026-0381`), `url 2.5.9` (`RUSTSEC-2026-0592`).
- **MSRV risk (`rust-version = "1.75"`):**
  - First-party code appears compatible with Rust 1.75 (uses `IsTerminal` 1.70, `Option::is_some_and` 1.70, `div_ceil` 1.73, `OnceLock` 1.70).
  - However, CI has never tested Rust 1.75, and `Cargo.lock` currently pins late-2026 crate versions (`icu_* 2.4.0`, `rustix 1.1.6`, `linux-raw-sys 0.12.1`, `indexmap 2.14.2`, `hashbrown 0.17.1`, `zmij 1.0.23`) whose minimum supported Rust versions exceed 1.75. Once the MSRV CI job is added, either pin compatible lockfile versions (e.g. `cargo +1.75` resolution) or explicitly raise `rust-version` to match reality.

## 4. `unsafe` Code Audit

Only **4** `unsafe` blocks exist in `rust/src/`:

1. `rust/src/main.rs:13` — `libc::signal(libc::SIGPIPE, libc::SIG_DFL)` (Unix). Sound; runs before any threads or I/O.
2. `rust/src/config/storage.rs:172` — `MoveFileExW` (Windows) with null-terminated UTF-16 `Vec<u16>` buffers and `MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH`. Sound.
3. `rust/src/auth/token.rs:315` — `flock(file.as_raw_fd(), LOCK_EX | LOCK_NB)` (Unix). Sound, though it redeclares `extern "C" fn flock` and hardcodes `LOCK_EX = 2`, `LOCK_NB = 4` instead of using `libc::flock` and `libc` constants already in `Cargo.toml`.
4. `rust/src/auth/token.rs:364` — `LockFileEx` (Windows) with a stack-allocated `Overlapped` outliving the synchronous call. Sound.

## 5. Audit Findings & Defects

### High / Security & Reliability (target: Batch 3 unless noted)

1. **UTF-8 panic in error redaction (`rust/src/api/errors.rs:118,185`):** `redact_urls` and `redact_key` call `to_lowercase()` (which can expand byte lengths for Unicode characters such as `İ` → `i\u{0307}`) and then slice the original `&str` using the lowercased byte index. A crafted API error body can panic the CLI. Use `to_ascii_lowercase()` or byte-level ASCII scanning.
2. **UTF-8 panic in `http::percent_decode` (`rust/src/http.rs:590`):** Slices `&value[index + 1..index + 3]` after `%` without checking UTF-8 char boundaries. A query string like `/callback?state=%é` on the OAuth loopback server can panic `aid login`. Decode from `&bytes[index + 1..index + 3]` via `std::str::from_utf8`.
3. **Symlink follow on lock file & config directory (`rust/src/auth/token.rs:269`, `rust/src/config/storage.rs:24,133`):**
   - `open_lock_file` does not refuse symlinks before `record_owner` calls `file.set_len(0)` (truncate). Use `O_NOFOLLOW` on Unix and verify regular file type.
   - `harden_dir` / `harden_file` use `fs::set_permissions`, which follows symlinks; `write_atomic` also calls `harden_file(path, mode)` *after* `replace_file` instead of setting permissions on the open temp fd prior to rename.
4. **`read_to_string_checked` TOCTOU & unbounded read (`rust/src/config/storage.rs:233`):** Calls `symlink_metadata` then `fs::read_to_string` in two separate operations and has no byte cap. Open with `O_NOFOLLOW` (Unix), check `file.metadata()`, and bound reads.
5. **Project files and update cache follow symlinks (`rust/src/config/project_config.rs:16`, `rust/src/update.rs:117`, `rust/src/cli/commands/sync.rs:43`, `rust/src/cli/commands/setup.rs:827`):** `.aid.json`, `.aid-setup-recovery.json`, and `update-check.json` are read with plain `read_to_string` instead of symlink-checked, size-bounded reads.
6. **Dangling symlink gap in `paths::ensure_within` (`rust/src/config/paths.rs:78`):** `existing.exists()` returns `false` for a dangling symlink pointing outside `root`, causing the loop to walk up to the parent and accept it; `canonicalize()` failure also falls through silently.
7. **Secrets exposed in `Debug` impls (`rust/src/auth/token.rs:27`, `rust/src/auth/oauth.rs:25`):** `Tokens` and `TokenResponse` derive `Debug` with plaintext tokens. Replace with redacted `Debug` implementations.
8. **Single-connection blocking in `CallbackServer` (`rust/src/auth/oauth.rs:296`):** Connections are handled serially; a local process trickling 1 byte every 1.9 s blocks the legitimate browser callback until `AIDC_CALLBACK_TIMEOUT_MS` expires.
9. **Path traversal in `installed_sdk_version` (`rust/src/project/detect.rs:328`):** Splits `sdk` on `/` and joins onto `node_modules` without validating containment (`..` segments could escape `node_modules` when `.aid.json` is untrusted).
10. **Redaction gaps (`rust/src/api/errors.rs:143,163`):** `redact_bearer` splits only on ASCII space (misses `Bearer\t<tok>`, `"Bearer <tok>"`, `Basic <b64>`). `SENSITIVE_KEYS` misses `code_verifier`, `cookie`, `set-cookie`, `proxy_authorization`, `private_key`, `x-api-key`, `x-auth-token`, `session_id`, `secret`, `token`.
11. **Terminal escape injection on display fields (`rust/src/terminal/output.rs`):** Untrusted API values (app/client names, descriptions) are printed without stripping C0/C1/ANSI escape sequences (unlike `api::errors::sanitize_detail`).

### Medium / Correctness & Compatibility

12. **`token::load_from` mutates permissions on read (`rust/src/auth/token.rs:153`):** Calls `harden_dir` and `harden_file`. `aid doctor` must be strictly read-only, so it needs a separate read-only inspection API (Batch 2).
13. **`Tokens::from_json` float `expires_at` mismatch (`rust/src/auth/token.rs:114`):** Pre-validation accepts integral floats (e.g. `1.7e12`), but the subsequent `serde_json::from_value::<Tokens>` rejects floats for `Option<i64>`.
14. **Redirect timeout is per-hop, not total (`rust/src/http.rs:162`):** `ureq::AgentBuilder::timeout` applies per hop; 5 redirects can consume up to 6× `self.timeout`.
15. **`NO_PROXY=""` shadows `no_proxy` (`rust/src/http.rs:453`):** Unlike `proxy_setting`, `no_proxy_matches` does not skip empty values.
16. **Semver lower bound missing (`rust/src/cli/commands/setup.rs:787`):** `sdk_range_compatibility("^1.2.3", "1.0.0")` and `("~1.2.3", "1.2.0")` return `Some(true)` because only upper bounds are checked, not `actual >= expected`.
17. **Windows `bun` executable name (`rust/src/sdk/install.rs:257`):** Appends `.cmd` unconditionally (`bun.cmd`), whereas Bun on Windows is `bun.exe`.
18. **`aid link --force` fails on corrupt `.aid.json` (`rust/src/cli/commands/link.rs:57`):** Calls `project_config::read` unconditionally even with `--force`, preventing replacement of broken JSON.
19. **`aid setup` drift & recovery gaps (`rust/src/cli/commands/setup.rs`):**
    - Escaping `sdk_path` silently falls back to default `libs/library-release.aar` instead of reporting an error.
    - `verify_android_artifact` I/O errors are collapsed into "checksum differs".
    - `project.sdk_version` is never populated after install.
    - `finish_failed_setup` does not update `stage` to `cleanup-required` on incomplete rollback (only `.aid.json` write failure does).
    - `inspect_existing_setup` prints `{manager} add` (which renders `npm add` instead of `npm install`).
20. **`update::is_newer` rejects pre-release current versions (`rust/src/update.rs:57`):** `is_newer("2.1.0", "2.1.0-rc.1")` returns `false`, so RC users would not see the stable `2.1.0` notice.
21. **Invalid `AIDC_UPDATE_URL` / `AIDC_SDK_RELEASE_BASE` silently ignored (`rust/src/update.rs:157`, `rust/src/sdk/install.rs:269`):** Invalid overrides silently fall back to defaults instead of failing or reporting in diagnostics.
22. **Extra arguments ignored on `clients delete` and `clients rotate-secret` (`rust/src/cli/commands/clients.rs:466,492`).**
23. **Integer overflow on `expires_at` / `leeway_ms` (`rust/src/auth/token.rs:141`, `rust/src/auth/oauth.rs:66`):** Use saturating arithmetic and clamp extreme `expires_in` values.
24. **SDK download / package manager metadata drift (`rust/src/sdk/install.rs:24`, `rust/src/project/detect.rs:14`):** `ANDROID_SDK_REPO` still points to `aceyash-dev/ace-id-sdk` (renamed to `tab-gl/aid-sdk`, currently relying on a 301 redirect). `ace-id-sdk` on npm was unpublished on 2026-12-15 (`08:32:23Z`).

### Low / Performance, UX & Documentation

25. **No HTTP connection/TLS reuse (`rust/src/http.rs:162`):** Every request creates a brand-new `ureq::Agent`.
26. **Color detection mixes stdout & stderr (`rust/src/terminal/output.rs:27`):** `colors_enabled()` caches `stdout.is_terminal()` in a single `OnceLock` and uses it for `failure()`/`warn()` on `stderr`.
27. **Spinner writes to stdout (`rust/src/terminal/spinner.rs:40`):** Moving progress indicators to `stderr` keeps piped stdout clean.
28. **Timeout label precision in `sdk/install.rs:96`:** Prints `timeout.as_secs()` (`0s` for 300 ms) instead of `util::js_seconds`.
29. **Subcommand `--help` / `-h` inconsistency:** `apps` and `clients` accept `help`/`--help` (not `-h`); `setup`, `link`, `sync`, `login`, `logout` do not accept `--help` cleanly; `login` and `logout` ignore unknown flags.
30. **Doc drift:**
    - `CHANGELOG.md:4` points to `../CHANGELOG.md` instead of `CHANGELOG-v1.md`.
    - `npm/ace-id-cli/README.md` is missing the `Update notices` section from `rust/README.md` and uses relative links (`docs/...`, `../LICENSE`) that break on npmjs.org.
    - `rust/README.md` omits `armv7-unknown-linux-gnueabihf` from the supported platforms table.
    - `rust/docs/CONFIGURATION.md` omits `AIDC_SDK_INSTALL_TIMEOUT_MS` and `CI`, and still claims proxy auth is completely unsupported.
31. **Test isolation:** `auth::refresh::tests::missing_session_reports_not_signed_in` reads the real user config dir; `sdk::install::tests::install_timeout_override_is_validated` mutates process-wide `AIDC_SDK_INSTALL_TIMEOUT_MS`.

## 6. Duplicated Logic & Error-Handling Inconsistencies

- **Base64 encoding:** `util::base64url` and `http::base64_encode` (same algorithm, different alphabet/padding).
- **Percent-encoding:** `api::client::encode_segment` vs `auth::oauth::percent_encode` (slightly different unreserved sets; `tests/support/mod.rs::decode` also duplicates `http::percent_decode`).
- **Scope deduplication:** `setup::normalize_scopes` vs inline loop in `sync.rs:218`.
- **Dependency presence check:** `project::detect::has_dependency_entry` vs `sdk::install::has_dependency`.
- **Local `.aid.json` reading:** `config::project_config::read` vs custom `clients::read_local_config` and raw `sync.rs:43`.
- **OAuth client validation:** `link::validate_client` vs inline validation in `sync.rs:138`.
- **Redirect mismatch computation:** Computed twice in `clients.rs` (`relationship_status` and `--json` projection).
- **Hardcoded `user-agent`:** `"ace-id-cli"` repeated in `sdk/install.rs` (2 places) and `update.rs` (1 place); absent in `api/client.rs`.
- **Stringly-typed error matching:** `token.rs` matches `"INVALID_FILE_TYPE"`, `refresh.rs` matches `err.message().starts_with("Refresh failed because the session is no longer valid")`, `setup.rs` matches `err.message().contains("invalid JSON")`. `AidError` should gain an optional structured `ErrorKind` (while preserving exact `Display` messages and default exit code 1).
- **Unused-code suppressors:** `link.rs:169` (`let _ = string_list(...)`), `setup.rs:678` (`let _ = sha256_file;`), and unread `args::ParseError::message`.
- **Config vs usage evaluation order:** `setup`, `link`, `sync`, `apps`, and `clients` call `Config::from_env()?` before validating usage/flags, unlike `whoami`, `test-auth`, `--help`, and `--version`.

## 7. Packaging & Release Workflow Gaps

- **Prerelease isolation bug (`.github/workflows/rust-v2.yml:9,244,287,337`):** `tags: ['v2*']` and `startsWith(github.ref, 'refs/tags/v2')` match `v2.1.0-rc.1`, and `npm publish --access public` omits `--tag next` — an RC tag would overwrite npm `latest` and create a non-prerelease GitHub Release.
- **Path filter on tag push (`.github/workflows/rust-v2.yml:10`):** GitHub Actions evaluates `push.paths` only for branches, not tags, so splitting `rust-v2.yml` (CI), `release-candidate.yml` (`v[0-9]+.[0-9]+.[0-9]+-rc.[0-9]+`), and `release-stable.yml` (`v[0-9]+.[0-9]+.[0-9]+`) with `workflow_call` for shared build/test removes ambiguity.
- **No Cargo/crates.io publish job:** Must add gated `cargo publish --locked` (using `CARGO_REGISTRY_TOKEN`) plus `--dry-run` packaging validation in CI, and complete crates.io metadata in `rust/Cargo.toml` (`readme`, `homepage`, `keywords`, `categories`, `include`).
- **Package rename constraints (`tab-gl/aid-cli`):**
  - **npm:** Must be scoped with `@` (`@tab-gl/aid-cli`). `ace-id-cli` was unpublished on 2026-12-15 (`08:18:42Z`); `@tab-gl/aid-cli` is currently unpublished. Directory `npm/ace-id-cli` should move to `npm/aid-cli`.
  - **Cargo (crates.io):** Slashes and `@` are disallowed by Cargo; both `aid-cli` and `tab-gl-aid-cli` are currently unclaimed on crates.io (awaiting maintainer choice between `aid-cli` and `tab-gl-aid-cli`).
- **Missing CI checks:** No `--locked` flag on release builds, no MSRV 1.75 job, no `cargo audit` / `cargo deny`, no `npm pack --dry-run` / tarball contents check, no Windows ARM64 target, no full integration test run on Windows/macOS (only `token::tests` runs on non-Linux native targets), and Node.js 20 action deprecation warnings (`checkout@v4`, `upload-artifact@v4`, `download-artifact@v4`, `setup-node@v4`, `action-gh-release@v2`).
- **No `aid doctor` implementation:** Confirmed absent from `rust/src/`.

## 8. v2.1.0-rc.1 Verification & Benchmark Results

Measured on GitHub Actions run `49525880372` (commit `a3db471`, branch `arena/788e3254-aid-cli`, 2026-12-15) — **14 / 14 jobs passed**:
`fmt` + `clippy -D warnings` + `cargo test --all-features --locked` + `cargo package --locked`, `cargo-audit` (0 advisories/yanks), MSRV check (Rust `1.88`), all 6 native platform build + test jobs (including Windows x64 full suite & Windows 11 ARM64 core suite), all 4 cross-compilation jobs (Linux armv7 + Android arm64/armv7/x64), and `verify-packaging` (`SHA256SUMS`, `node bin/aid.js --version`, `npm pack` verifying all 10 platform binaries).

### Codebase & test delta (`v2.0.2` → `2.1.0-rc.1`)

| Metric | `v2.0.2` | `2.1.0-rc.1` | Delta |
| --- | ---: | ---: | ---: |
| Rust source files (`rust/src/`) | 41 | 55 | +14 |
| Rust source lines (incl. unit tests) | 9,658 | 15,713 | +6,055 |
| Integration test files (`rust/tests/`) | 12 | 15 | +3 |
| `#[test]` count (unit + integration) | 261 (156 + 105) | 303 (180 + 123) | +42 |
| `unsafe` blocks (`rust/src/`) | 4 | 5 | +1 (`libc::kill` on Unix SDK timeout) |
| Declared MSRV (`rust-version`) | `1.75` (untested) | `1.88` (CI-verified) | +13 minor |
| `cargo-audit` findings | 3 advisories + yanked `serde` | 0 | Resolved |

Note: `auth/token.rs` `flock` now uses `libc::flock` and `libc` constants instead of a hand-rolled `extern "C"` declaration. The 5 `unsafe` blocks are `main.rs:13` (`SIGPIPE`), `storage.rs:208` (`MoveFileExW`), `auth/token.rs:441` (`libc::flock`), `auth/token.rs:490` (`LockFileEx`), and `sdk/install.rs:217` (`libc::kill`).

### Startup latency & peak RSS (`ubuntu-latest`, `x86_64-unknown-linux-gnu`)

Apples-to-apples comparison on the same runner (`25` warm runs per command, `AIDC_NO_UPDATE_CHECK=1`, `NO_COLOR=1`, empty `XDG_CONFIG_HOME`):

| Command | `v2.0.2` cold / med / min | `v2.0.2` RSS | `2.1.0-rc.1` cold / med / min | `2.1.0-rc.1` RSS |
| --- | --- | ---: | --- | ---: |
| `aid --version` | 1.17 / 0.64 / 0.62 ms | 3,200 KB | 0.97 / 0.67 / 0.65 ms | 3,236 KB |
| `aid --help` | 0.84 / 0.79 / 0.76 ms | 3,336 KB | 0.92 / 0.83 / 0.81 ms | 3,252 KB |
| `aid logout` | 1.60 / 1.19 / 1.10 ms | 3,420 KB | 11.91 / 1.19 / 1.12 ms | 3,492 KB |

### Release binary sizes (`2.1.0-rc.1`, run `49525880372`)

| Target | Asset | `v2.0.2` bytes | `2.1.0-rc.1` bytes | Delta |
| --- | --- | ---: | ---: | ---: |
| `x86_64-unknown-linux-gnu` | `aid-x86_64-unknown-linux-gnu` | 2,022,616 | 2,258,000 | +235,384 |
| `aarch64-unknown-linux-gnu` | `aid-aarch64-unknown-linux-gnu` | 1,774,544 | 1,971,208 | +196,664 |
| `armv7-unknown-linux-gnueabihf` | `aid-armv7-unknown-linux-gnueabihf` | 1,510,656 | 1,707,292 | +196,636 |
| `x86_64-pc-windows-msvc` | `aid-x86_64-pc-windows-msvc.exe` | 1,713,664 | 1,927,168 | +213,504 |
| `aarch64-pc-windows-msvc` | `aid-aarch64-pc-windows-msvc.exe` | — (new) | 1,674,240 | +1,674,240 |
| `aarch64-apple-darwin` | `aid-aarch64-apple-darwin` | 1,536,656 | 1,686,976 | +150,320 |
| `x86_64-apple-darwin` | `aid-x86_64-apple-darwin` | 1,743,600 | 1,961,744 | +218,144 |
| `aarch64-linux-android` | `aid-aarch64-linux-android` | 1,730,840 | 1,912,208 | +181,368 |
| `armv7-linux-androideabi` | `aid-armv7-linux-androideabi` | 1,140,828 | 1,288,468 | +147,640 |
| `x86_64-linux-android` | `aid-x86_64-linux-android` | 2,005,600 | 2,244,888 | +239,288 |
| **Original 9 binaries** | | **15,179,004** | **16,957,952** | **+1,778,948** |
| **All 10 binaries** | | — | **18,632,192 (17.77 MiB)** | — |
| `SHA256SUMS` | `SHA256SUMS` | 846 | 944 | +98 |
| npm tarball (`@tab-gl/aid-cli`) | `tab-gl-aid-cli-2.1.0-rc.1.tgz` (14 files) | — | 10,395,949 (9.91 MiB) | — |

### Remaining follow-up notes

- **JS SDK package (`ace-id-sdk`):** Kept as `ace-id-sdk` for compatibility with existing CLI tests and contracts; as of 2026-12-15 `ace-id-sdk`, `@tab-gl/aid-sdk`, and `ace-id` return HTTP 404 on npm (while `tab-gl/aid-sdk` declares `ace-id` `0.2.5`). Android SDK repo URL is updated to `tab-gl/aid-sdk` (release `1.1`).
- **Windows bugs caught & fixed by enabling native CI tests:**
  1. `config::storage::replace_file` now retries `MoveFileExW` briefly on transient `ERROR_ACCESS_DENIED` (5) / `ERROR_SHARING_VIOLATION` (32), and `readers_never_observe_a_partial_document` uses a `Drop` stop-guard + bounded deadline so a writer panic or tight reader spin can no longer deadlock.
  2. `config::paths::tests::xdg_config_home_is_respected` now asserts `APPDATA` resolution on Windows rather than calling `config_dir_from` with only `XDG_CONFIG_HOME`.
  3. `http::classify` / body reads now check `std::io::ErrorKind::TimedOut` / `WouldBlock` and Windows `WSAETIMEDOUT` (`os error 10060`) in addition to message substrings.
- **Release publishing:** No release tags have been pushed. Before tagging `v2.1.0-rc.1`, confirm repository secrets `NPM_TOKEN` and `CARGO_REGISTRY_TOKEN` are configured (unavailable to inspect via `gh secret list` HTTP 403) and mark PR #20 ready for review/merge.

---

## 9. Final `2.1.0` Verification & Benchmark Results

Promoted directly to stable **`2.1.0`** (skipping `rc.X`) after completing P0
release hardening (`aid migrate`, `aid doctor --fix --dry-run` / `--report`,
rollback helpers & `aid upgrade --rollback`, JSON contract tests, recovery
tests), P1 CLI workflows (named profiles, multi-project registry,
`aid network diagnose`, `aid upgrade --channel stable|next`), the JS SDK rename
from `ace-id-sdk` to **`ace-id`** with `aid sdk install <ver>` / `pin` / `unpin`,
UX & accessibility modernization (global UI flags, structured errors +
`AIDC_ERROR_FORMAT=json`, command discovery, interactive TTY dashboard,
zero-dependency raw-mode searchable `select`, setup wizard `back`/`cancel`),
`rust/docs/ROLLBACK.md`, and the drop-in `docs/` bundle.

- **CI run:** `49554147634` (commit `e6dcda7`, **14/14 `completed/success`** —
  `fmt`, `clippy -D warnings`, `cargo test`, `cargo package`, `cargo-audit`,
  MSRV `1.88`, 6 native targets incl. `windows-11-arm`, 3 Android targets,
  `linux-arm32`, and `verify SHA256SUMS + npm tarball (10 targets)`).
- **Dependencies:** 90 locked crates (0 new dependencies added, 0 advisories).
- **Codebase & tests:** 61 `rust/src/*.rs` files (21,336 lines, 188 `#[test]`
  unit tests), 18 `rust/tests/*.rs` files (4,751 lines, 135 `#[test]`
  integration tests) — **323 `#[test]` total** (`+20` vs `2.1.0-rc.1`).

### Startup & memory (`ubuntu-latest`, run `49554147634`, check-run `152576082615`)

| Command | `v2.0.2` cold / med / min | `v2.0.2` RSS | `2.1.0` cold / med / min | `2.1.0` RSS |
| --- | --- | --- | --- | --- |
| `--version` | 1.42 / 0.96 / 0.89 ms | 3,092 KB | 1.43 / 0.93 / 0.91 ms | 3,228 KB |
| `--help` | 1.11 / 1.09 / 1.04 ms | 3,320 KB | 1.22 / 1.17 / 1.14 ms | 3,388 KB |
| `logout` | 1.56 / 1.42 / 1.33 ms | 3,544 KB | 4.05 / 1.46 / 1.34 ms | 3,492 KB |

### Staged release asset sizes (`2.1.0`, run `49554147634`, check-run `152577394023`)

| Target | Asset | `2.1.0` bytes |
| --- | --- | --- |
| `x86_64-unknown-linux-gnu` | `aid-x86_64-unknown-linux-gnu` | 2,521,176 |
| `aarch64-unknown-linux-gnu` | `aid-aarch64-unknown-linux-gnu` | 2,167,856 |
| `armv7-unknown-linux-gnueabihf` | `aid-armv7-unknown-linux-gnueabihf` | 1,969,460 |
| `x86_64-pc-windows-msvc` | `aid-x86_64-pc-windows-msvc.exe` | 2,157,056 |
| `aarch64-pc-windows-msvc` | `aid-aarch64-pc-windows-msvc.exe` | 1,876,480 |
| `aarch64-apple-darwin` | `aid-aarch64-apple-darwin` | 1,869,968 |
| `x86_64-apple-darwin` | `aid-x86_64-apple-darwin` | 2,175,448 |
| `aarch64-linux-android` | `aid-aarch64-linux-android` | 2,120,872 |
| `armv7-linux-androideabi` | `aid-armv7-linux-androideabi` | 1,450,868 |
| `x86_64-linux-android` | `aid-x86_64-linux-android` | 2,504,096 |
| **Original 9 binaries** | | **18,936,800** (`+3,757,796` vs `v2.0.2`) |
| **All 10 binaries** | | **20,813,280 (19.85 MiB)** |
| `SHA256SUMS` | `SHA256SUMS` | 944 (all 10 entries verified `OK`) |
| npm tarball (`@tab-gl/aid-cli`) | `tab-gl-aid-cli-2.1.0.tgz` (14 files) | 11,486,785 (10.95 MiB) |

### Post-merge release checklist

1. Confirm `NPM_TOKEN` and `CARGO_REGISTRY_TOKEN` repository secrets are set
   before pushing tag `v2.1.0` (which triggers `.github/workflows/release-stable.yml`).
2. Publish the **`ace-id`** JavaScript/TypeScript SDK package to npm (currently
   declared as `0.2.5` in `tab-gl/aid-sdk`).

