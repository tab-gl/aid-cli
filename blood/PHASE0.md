# Phase 0 — Blood capability check for the `aid` CLI rewrite

**Scope of this document.** Per the task, this is written *before* any Blood is
written. It assesses, capability by capability, whether Blood's standard library
can supply what `aid` needs, and applies the decision rule:

> if TLS, randomness or secure storage would have to be built on Blood's
> unaudited crypto, stop and say so — do not hand-roll it. In that case report
> which commands are unaffected and rewrite only those.

## How facts were established

- Blood is a **pre-alpha systems language, v0.0.19, released 2026-12-22** on
  GitHub (`anomalyco/blood`). Its own README carries this warning (verbatim):
  *"Blood is early pre-alpha and will change a lot, with no backward
  compatibility before 1.0. The ownership checker has known gaps. The
  cryptography and TLS are unaudited. **Do not use them in production.**"*
- The package surface was confirmed through the GitHub API (`api.github.com`,
  which is reachable from the sandbox): `pkg/` contains `tls`, `terminal`, `vt`,
  `ui`, `tui`, `http`, `jwt`, `verify`, `semver`, `kv`, `sql`, `bsqlite`,
  `crypto`-related primitives (`secp256k1`, `kzg`, `merkle`, `noise`) — but
  **no OS keychain / credential-store package**. `std/` contains `json`,
  `crypto`, `bytes`, `text`, `io`, `cli`, `hash`, `enc`, `fs_ops`.
- The Rust spec being matched was read directly from `rust/src/...` and
  `rust/docs/...` (command surface, JSON contracts, the v2.1 baseline, and the
  1,694-line `terminal/` module).

## Capability matrix

### 1. TLS client for the OAuth/PKCE HTTPS flow against Ace ID
- **Blood std has it?** Yes — `pkg/tls` and `pkg/http` exist.
- **Verdict:** ❌ **BLOCKER.** The package is explicitly *unaudited* and the
  project's own warning says *do not use it in production*. The decision rule is
  triggered: the OAuth Authorization-Code-with-PKCE flow, every Admin API call
  (`/me`, `/apps`, `/clients`, …), `aid setup`, `aid link`/`sync` validation,
  `aid network diagnose`, and the release fetch in `aid upgrade` all ride this
  unaudited TLS. We will **not** hand-roll a TLS stack, and we will not route
  real credentials through unaudited crypto.

### 2. sha2 + base64url for PKCE, getrandom / OS randomness
- **Blood std has it?** `std/crypto` and `pkg/jwt` exist (unaudited). `sha256`
  is available. `base64url` is trivially implementable by hand (it is in
  `rust/src/util.rs` and needs no library). OS randomness (`getrandom`) would
  come from Blood's syscall/FFI layer.
- **Verdict:** ❌ **BLOCKER by association.** Even though base64url and a raw
  `getrandom` syscall are individually safe, PKCE's verifier *requires* an
  audited CSPRNG and the challenge *requires* SHA-256, both of which live in
  Blood's unaudited `crypto`. The decision rule names randomness as a stop
  condition when it would be built on unaudited crypto. PKCE cannot be done
  safely → the whole auth path is blocked (compounds item 1).

### 3. OS secure storage / keychain for the token file
- **Blood std has it?** **No.** There is no Keychain / Credential-Manager /
  libsecret package. The closest primitives are `pkg/kv` and `pkg/bsqlite`
  (on-disk stores), not OS-backed secure storage.
- **Verdict:** ❌ **BLOCKER.** Storing `tokens.json` currently relies on a
  `0600` file under the config dir; a real keychain would need hand-rolled
  FFI to each OS secret store. The rule says *do not hand-roll it*. The token
  file is therefore only safe to *delete* (offline) in Blood, not to *write*
  via an audited secret store. Net effect: anything that obtains or persists a
  session stays in Rust.

### 4. Browser launch, URL parsing, JSON (serde_json-equivalent)
- **Browser launch:** No `pkg/open`. Would need to shell out to
  `open`/`xdg-open`/`start` — feasible, but it is part of the blocked TLS flow.
- **URL parsing:** `rust` uses the `url` crate. Blood has `pkg/http` (URL
  handling) and `std/text`; a minimal RFC-3986 parser is also easy to port
  from `util.rs`. Feasible where needed — but only the blocked commands need it.
- **JSON:** ✅ **Available and solid.** `std/json` with `@derive(std.Json)`
  is Blood's serde-equivalent; insertion order is preserved. JSON output for
  the *unaffected* commands (`config show --json`, `doctor --json`,
  `cache status --json`, `project`/`sdk status --json`) is fully achievable.

### 5. Terminal output — hand-written layer
- **Requirement:** write it ourselves in plain stdout + ANSI escapes, no TUI
  library. Capabilities needed: `terminal_width`, ANSI colours, glyphs, tables,
  wrapping, prompts (`confirm`/`prompt`/`select`), `ProgressBar` spinner, and
  the accessibility flags (`--quiet`, `--verbose`, `--no-interactive`, `--json`,
  `--screen-reader`, `--ascii`).
- **Blood std has it?** `pkg/terminal` and `pkg/vt` exist but are *not* to be
  used (no full-screen TUI). Everything required is implementable with raw
  stdout writes + ANSI + a terminal-width probe (a `TIOCGWINSZ` ioctl on Unix,
  `GetConsoleScreenBufferInfo` on Windows, with an `80` fallback). The Rust
  `terminal/` module (output/prompts/spinner, 1,694 lines) is the exact spec.
- **Verdict:** ✅ **Available.** This layer is ported by hand in
  `blood/src/terminal/`.

### 6. Build targets: macOS arm64/x86_64, Linux, Windows, Android/Termux
- **Blood support matrix (per its docs):** macOS 15+ Apple Silicon and
  Linux x86-64/arm64 are first-class; Windows x86-64 is *experimental*;
  **Android/Termux is not a listed Blood target.**
- **Verdict:** ⚠️ **Partial gap.** macOS + Linux covered. Windows is
  experimental (acceptable for a dev preview, not for the production promise).
  **Android/Termux is unsupported** — this is a release-target regression vs.
  the current aid (which ships `armv7`/`aarch64`/`x86_64` Android Termux
  binaries). The npm wrapper and Homebrew/Scoop flows would also need Blood
  binaries in those shapes.

### 7. Cold start and binary size vs. current `aid`
- Current `aid` (v2.1.0, `opt-level="z"` + LTO + strip): ~1.4–2.5 MB per
  target, `--version` in ~0.9–1.4 ms, peak RSS ~3.2 MB (measured on GitHub
  Actions, see `rust/docs/V2_1_BASELINE.md` §8–9).
- **Verdict:** ❓ **Unmeasurable in this sandbox.** Blood cannot be installed
  here (see environment note below), so no binary can be built or benchmarked.
  Blood's zero-GC, value-semantics design *suggests* comparable-or-smaller
  binaries and sub-millisecond startup, but this is unverified. The benchmark
  harness in `blood/bench/` is provided to measure it once a toolchain exists.

## Environment constraints discovered in the sandbox

These are **separate** from the decision-rule blocker above and are reported so
the deliverable is not misrepresented as "verified":

- **No Blood toolchain.** `blood` is not installed. Its installer
  (`tools/install/install.sh`) downloads the prebuilt compiler from
  `raw.githubusercontent.com`, which is **blocked** in this sandbox's network
  egress (only `github.com`, `codeload.github.com`, `api.github.com`,
  `registry.npmjs.org`, `pypi.org`, `files.pythonhosted.org` are reachable).
- **No native toolchain for Blood.** Blood needs **Clang 16+** on Linux
  x86-64/arm64; this Debian 12 image has **no `clang` at all**, and `apt` is
  not reachable to install it.
- **No Rust toolchain either.** `rustc`/`cargo` are absent, so the *existing*
  Rust binary also cannot be built here to serve as the parity oracle.
- **Consequence:** the Blood source below is a **faithful behavioral and
  structural port** of the Rust implementation, but it is **UNVERIFIED** — it
  has not been type-checked, compiled, or run, and the parity harness /
  benchmarks in this repo cannot be executed in this sandbox. They are provided
  as artifacts to run in a proper Blood + Rust CI.

## Decision-rule outcome

The TS/crypto/secure-storage blockers (items 1–3) are decisive. **We stop on all
auth/network commands and rewrite only the unaffected (offline) commands in
Blood.** The `rust/` crate stays in place and keeps shipping; the Blood binary
covers the offline surface and delegates (or simply does not implement) the
network surface.

### Unaffected — rewritten in Blood (`blood/src/…`)
| Command | Why unaffected | Notes |
| --- | --- | --- |
| `logout` | Deletes `tokens.json` only (offline fs) | Path resolution + `remove_file`. |
| `project` | CWD-only framework/PM detection | Pure fs + JSON read. |
| `discover` | Offline command/manifest discovery | Pure. |
| `migrate` | Offline config migration | Pure fs + JSON. |
| `config show|validate|path` | Env/path resolution, no network | JSON uses `std/json`. |
| `cache status|clean` | `update-check.json` + `*.tmp` only | Never touches tokens/`.aid.json`. |
| `completions` | Emits script to stdout | Pure text. |
| `sdk status|repair` | Offline SDK detection/repair | `sdk install|update` (network) stays in Rust. |
| `doctor` (offline categories) | `system`, `installation`, `configuration`, `filesystem`, `project`, `sdk` | `auth`/`network`/`updates` categories that need TLS are deferred to Rust; `--offline` runs fully in Blood. |

### Blocked — stay in Rust (`rust/src/…`)
`login`, `whoami`, `test-auth`, `apps`, `clients`, `link`, `sync`, `setup`,
`network`, `upgrade` (online), `sdk install|update`, and the network/auth/updates
`doctor` categories. These cannot be responsibly implemented without audited
TLS, audited CSPRNG/SHA-256, and OS secure storage.

## Recommendation

1. Ship the Blood port for the offline surface as a **companion**, not a
   drop-in replacement, until Blood's TLS/crypto graduate from "unaudited."
2. Keep the Rust crate as the production binary for all auth/network commands.
3. Re-run Phase 0 when Blood publishes an audited `tls`/`crypto` and a
   keychain package; at that point the blocked commands can be ported.
4. The parity harness and benchmarks in this repo are ready to validate the
   offline commands the moment a Blood toolchain + the Rust binary are both
   buildable.
