# aid → Blood rewrite — progress report (2.1.0 target, Blood v0.0.19 pinned)

## Decision rule outcome (binding, from PHASE0)

Blood 0.0.19 ships TLS/crypto that the project itself marks **unaudited**, and
has **no OS secure storage**. Per the agreed rule, nothing (TLS, PKCE
randomness, token persistence) was hand-rolled: auth/network-bound commands
stay in the Rust binary. The rewrite covers the offline/unaffected surface.

## Files changed (this working branch, `arena/5281556c-aid-cli`)

New — `blood/` (39 files, ~7,650 lines of Blood + tooling):
- `PHASE0.md`, `README.md`, `package.blood`, `src/main.blood`
- `src/sys/{io,fs,env,tty}.blood` — localized std-FFI wrappers (every
  unverified Blood std call isolated here, RECONCILE-marked)
- `src/{util,error,update}.blood` — pure + offline ports
- `src/terminal/{output,prompts,spinner}.blood` — hand-written stdout+ANSI
  layer, faithful to the 1,694-line Rust spec; **no TUI dependency**
- `src/config/{paths,storage,profiles,project,projects,mod}.blood` — full
  config layer (atomic 0600 writes, symlink refusal, profile resolution,
  env/profile Config resolution incl. validation messages)
- `src/project/detect.blood`, `src/sdk/{semver,verify}.blood`
- `src/auth/token_inspect.blood` — read-only token inspection + local session
  delete under flock (no TLS/randomness involved)
- `src/doctor/{mod,engine,repair,report}.blood` +
  `src/doctor/checks/{mod,system,project_sdk,auth_net}.blood` — full doctor
- `src/cli/{mod,args}.blood`, `src/cli/commands/{mod,logout,cache}.blood`
- `blood/bench/{bench.py,README.md}`

New — `tools/parity/run_parity.py`: parity harness (Rust binary vs Blood
binary, byte-identical stdout/stderr/exit per case; TLS-bound cases recorded
as skipped-with-reason).

Unchanged: `rust/` (crate keeps shipping), `npm/` wrapper, `docs/`.

## Parity results

Harness **authored, not executed**: this sandbox has neither `rustc`/`cargo`
nor `bloodc`/Clang 16 (network to release assets is blocked) — no binary of
either kind can be built here, so no pass/fail numbers exist yet. Every Rust
unit-test module ported so far has its assertions transcribed as Blood test
blocks (marked `RECONCILE: move to *_tests.blood`) so `blood test` can run
them once the compiler is installed. The harness compares the two binaries'
byte outputs per command on a host with both builds.

## Bench numbers

Not measurable here (no binaries). `blood/bench/bench.py` measures cold start
(`--version`), `aid doctor --offline`, and `cache status --json` for Rust vs
Blood, median/p95/min/max plus binary sizes; ready to run on a build host.

## Blockers

1. **Blood toolchain unavailable in the sandbox** — cannot compile, run
   `blood test`, or reconcile `src/sys/*` against the real 0.0.19 std.
2. **No Rust toolchain** — cannot build the reference binary for parity.
3. **Unaudited TLS/crypto + no keychain** (project decision rule) — `login`,
   `setup`, `link`, `sync`, `apps`, `clients`, `whoami`, `test-auth`,
   `network`, `upgrade`, `sdk install`, and doctor's live network/updates
   checks stay in Rust. Re-run PHASE0 when Blood ships audited crypto.

## Remaining ports (command by command, per plan)

`config show/validate/path` → `project` subcommands → `sdk status/repair` →
`discover` → `migrate` → `completions`, each with its Rust tests as the
oracle, in that order.
