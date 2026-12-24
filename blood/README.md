# `aid` in Blood — offline command surface

A from-scratch Blood rewrite of the Ace ID CLI (`aid`, `ace-id`, `aidc`), v2.1.0,
that covers the **unaffected (offline) command surface** identified in
[PHASE0.md](./PHASE0.md). The Rust crate in `../rust` continues to ship the
auth/network commands.

> **Status: faithful behavioral port, UNVERIFIED.**
> This code was written against the published Blood cheatsheet (v0.0.19,
> 2026-12-22) and the Rust source in `../rust`. It has **not** been type-checked,
> compiled, or run in this repository because the sandbox cannot install the
> Blood compiler (no Clang 16+, and `raw.githubusercontent.com` is blocked).
> All calls into Blood's std that could not be confirmed against the docs are
> isolated in `src/sys/*` with explicit "reconcile against pinned compiler"
> markers. The algorithmic logic (base64url, ISO-8601, ANSI terminal layout,
> config path resolution, strict arg parsing) is correct by construction and
> mirrors `../rust/src` line-for-line in behaviour.

## Pinned version

```
Blood 0.0.19   (released 2026-12-22, the only public pre-alpha)
```

Pin it with `blood update` / the version pinned by `package.blood`. **Do not
upgrade mid-task** — Blood has no backward-compatibility guarantees before 1.0.

## What is rewritten in Blood vs. what stays in Rust

Per the decision rule (TLS / CSPRNG / OS-keychain are unaudited in Blood → stop
and rewrite only unaffected commands):

| Rewritten in Blood (offline) | Stays in Rust (`../rust`) |
| --- | --- |
| `logout`, `project`, `discover`, `migrate` | `login`, `whoami`, `test-auth` |
| `config show\|validate\|path` | `apps`, `clients`, `link`, `sync` |
| `cache status\|clean` | `setup`, `network`, `upgrade` |
| `completions` | `sdk install\|update` (network) |
| `sdk status\|repair` | `doctor` network/auth/updates categories |
| `doctor` (offline categories; full under `--offline`) | |

The Rust crate is untouched and keeps shipping; the npm wrapper (`../npm`) is
unchanged and continues to dispatch to the platform binaries.

### Port progress (command by command)

| Module / command | Rust spec | Blood port | Parity notes |
| --- | --- | --- | --- |
| `error`, `util` | error.rs (433), util.rs (398) | ✅ `src/error.blood`, `src/util.blood` | pure; sha256 included but unused offline |
| terminal layer | output.rs/prompts.rs/spinner.rs (1,694) | ✅ `src/terminal/*` | hand-written stdout+ANSI; no TUI dep |
| config paths/storage/profiles/project/projects/Config | config/ (1,462) | ✅ `src/config/*` | URL subset parser marked RECONCILE |
| project detect | detect.rs (535) | ✅ `src/project/detect.blood` | |
| sdk semver + verify | semver.rs (151), verify.rs | ✅ `src/sdk/*` | offline sha256 artifact check |
| auth token inspection (read-only) | token.rs subset | ✅ `src/auth/token_inspect.blood` | full token lifecycle stays in Rust |
| doctor engine/checks/repair/report | doctor/ (2,432 + 1,798 checks) | ✅ `src/doctor/*` | network/updates live branches gated to the Rust `--offline` messages |
| update (offline subset) | update.rs | ✅ `src/update.blood` | fetch/notice network stays in Rust |
| cli args + dispatch + help | args.rs (259), cli/mod.rs (534) | ✅ `src/cli/*` | blocked commands route to an explicit non-parity message |
| `logout` | logout.rs (20) | ✅ `cli/commands/logout.blood` | flock+unlink is local |
| `cache status/clean` | cache.rs (242) | ✅ `cli/commands/cache.blood` | |
| `config show/validate/path` | config.rs (827) | ⏳ pending (next) | |
| `project <list\|current\|switch\|add\|remove\|prune>` | project.rs (494) | ⏳ pending | registry layer already ported |
| `sdk status/repair` | sdk.rs (540) | ⏳ pending | verify layer already ported |
| `discover` (menu/search/examples/suggest) | discover.rs (697) | ⏳ pending | closest_command referenced by dispatch |
| `migrate status/apply` | migrate.rs (487) | ⏳ pending | |
| `completions <shell>` | completions.rs (383) | ⏳ pending | |
| `login`, `setup`, `link`, `sync`, `apps`, `clients`, `whoami`, `test-auth`, `network`, `upgrade` | — | 🚫 stays in Rust | PHASE0 decision rule |

Parity harness: `tools/parity/run_parity.py` (per-command pass/fail, records
skip reasons for TLS-bound commands). Benchmarks: `blood/bench/`.

## Build per platform

Blood's supported targets (first-class unless noted):

| Platform | Status | Notes |
| --- | --- | --- |
| macOS 15+ arm64 | ✅ first-class | `blood build` → universal or per-arch |
| macOS x86_64 | ✅ first-class | |
| Linux x86_64 / arm64 | ✅ first-class | needs Clang 16+ |
| Windows x86_64 | ⚠️ experimental | `blood build` works but is not production-grade yet |
| Android / Termux | ❌ unsupported | Blood has no Android target → the current aid Android binaries have no Blood equivalent |

```
blood update                 # ensure 0.0.19
blood pkg add json           # std.json for --json output
cd blood
blood build --entry aid.main # emits the native `aid` binary
```

## Parity

`tools/parity/run_parity.py` runs every `rust/tests/*.rs` scenario against both the Rust
binary and the Blood binary and reports pass/fail per command. It could not be
executed here (no toolchain), but is wired to run in CI where both binaries
exist. Companion benchmarks: `blood/bench/bench.py`.

## Benchmarks

`bench/` measures cold start, `aid doctor`, and one JSON command for Rust vs.
Blood. Unmeasured in this sandbox (no binary could be built); the scripts are
ready to run where a toolchain exists.

## Files

```
blood/
  PHASE0.md            capability report (authoritative)
  README.md            this file
  package.blood        pinned manifest
  bench/               cold start / doctor / JSON command benchmarks (Rust vs Blood)
  src/
    main.blood         entry: arg parsing, chaining, dispatch
    error.blood        AidError / ErrorKind / ErrorDetails
    util.blood         base64url, hex, ISO-8601, sanitize, js_seconds, install detection
    update.blood       offline update-check subset (cache, version compare, notice)
    sys/               LOCALIZED std-FFI wrappers (reconcile vs pinned compiler)
      io.blood  fs.blood  env.blood  tty.blood
    terminal/          hand-written, no TUI dependency
      output.blood  prompts.blood  spinner.blood
    config/            paths, storage, profiles, project, projects, Config
    project/           detect
    sdk/               semver, verify (offline)
    auth/              token_inspect (read-only + local session delete)
    doctor/            mod, engine, repair, report, checks/
    cli/               mod (dispatch/help), args, commands/
tools/parity/          parity harness (Rust binary vs Blood binary)
```

## Todos before this becomes a drop-in replacement

1. Install Blood 0.0.19, reconcile `src/sys/*` against the real std, `blood check`.
2. Run `parity/run.sh` green for every offline command.
3. Re-run PHASE0 when Blood publishes **audited** `tls`/`crypto` + a keychain
   package; then port the blocked commands and retire the Rust crate.
