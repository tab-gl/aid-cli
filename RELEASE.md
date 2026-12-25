# Release runbook

**Principle: one official release source, multiple installation methods.**
GitHub Releases on this repository is the single source of truth for what
ships. Every other channel (curl installer, apt, Homebrew)
serves the **same assets, same version, same SHA256SUMS** from the same
release run — a channel is never bumped alone, and versions never differ
across package managers.

`rust/` is the reference implementation and parity oracle — see
[rust/README.md](rust/README.md). It is never released or packaged.

Two workflows split the work:

| Workflow | Trigger | Does |
|---|---|---|
| `release-stable.yml` | stable tag `vX.Y.Z` | CI gates → build 5 platform binaries → GitHub release + `SHA256SUMS` |
| `release-distribution.yml` | same stable tag (or manual dispatch with a `tag` input) | downloads the release assets → R2 (`dl.ace-base.cc`) → apt repo → Homebrew tap → Scoop bucket |
| `release-candidate.yml` | `vX.Y.Z-rc.N` | CI gates → build → GitHub **prerelease** only; no channel is touched |

## Prerequisites (provision once, owner-side)

Repository secrets on `tab-gl/aid-cli`:

| Secret | Purpose |
|---|---|
| `CLOUDFLARE_API_TOKEN` | R2 write on the `ace` bucket (Account → Workers R2 Storage: Edit) |
| `CLOUDFLARE_ACCOUNT_ID` | Cloudflare account id |
| `GPG_PRIVATE_KEY` | armored private key that signs the apt repo (`InRelease`, `ace-base.gpg`) |
| `GPG_PASSPHRASE` | passphrase for that key |
| `DIST_TOKEN` | fine-grained PAT with `contents:write` on `tab-gl/homebrew-tap` and `tab-gl/scoop-bucket` |

Download host: `https://dl.ace-base.cc/aid/` (R2 bucket `ace`, keys `ace/aid/…`
and `ace/apt/…`).

## Release order

### 1. Real Rust-vs-Zig parity + FFI CI green

Push the release branch/tag — CI (`.github/workflows/ci.yml`) is the gate:

- **rust-core job:** fmt/clippy/test of `aid-core` at the pinned 1.88.0
  toolchain, staticlib build, FFI symbol contract (9 exports via `nm`).
- **zig-shell job:** pinned 0.14.1 build, unit tests, and the budget gates —
  binary < 4 MiB (real rustls+ring core measures ~2.9 MiB), cold start < 1 ms
  (min of 200), 500 fuzzed argv vectors
  with no panics — measured on the shipping config
  (`-Drelease -Dcore=true -Dcpu=baseline`).
- **parity job:** builds the Rust oracle binary and the Zig binary **with the
  real core staticlib** and runs `tools/parity/run_parity.py`; any
  byte-diff in exit code / stdout / stderr fails the job.

Done when: the whole CI run is green on the commit the tag will point to.

### 2. Verify all platform binaries and checksums

`release-stable.yml` builds the 9-target matrix (Linux x64/arm64/armv7, macOS arm64/x64, Android arm64/armv7/x64, Windows x64; Windows ARM64 is not built)
(x86_64/aarch64/armv7 × linux/windows/macos/android triples; Zig shell +
per-triple `libaid_core.a`) and runs `.github/scripts/stage_release.sh`,
which refuses to stage missing or non-executable artifacts and enforces
`--expect-version` against the tag. `SHA256SUMS` is generated over the staged
binaries.

Done when: the `build-platforms` job matrix is green and the staged release
contains 10 binaries + `SHA256SUMS`.

### 3. Publish GitHub Release `v2.2.2-rc.1`

Tag and push; `release-candidate.yml` runs CI + the platform matrix and
publishes the GitHub **prerelease** (binaries + `SHA256SUMS`). Prereleases do
**not** touch brew/scoop/apt — package-manager channels serve stable only.

Verify before validation begins:

```sh
gh release view v2.2.2-rc.1 --json assets --jq '.assets[].name'   # 10 assets (9 binaries + SHA256SUMS)
sha256sum -c <(gh release download v2.2.2-rc.1 -p SHA256SUMS -O -) --ignore-missing
```

### 4. After validation, publish `v2.2.2`

Tag `v2.2.2`. `release-stable.yml` builds the matrix and creates the GitHub
release; `release-distribution.yml` then starts on the same tag and, from that
release's assets:

- uploads the binaries, `SHA256SUMS`, `install.sh` and `latest` to R2 under
  `ace/aid/` (served at `https://dl.ace-base.cc/aid/`)
- builds the apt repo, signs it with `GPG_PRIVATE_KEY`, uploads it to
  `ace/apt/`
- bumps `tab-gl/homebrew-tap` (`Formula/aid.rb`) through
  `.github/scripts/update_distribution.py`; the Scoop bucket manifest is
  written whenever the Windows x64 binary is in the release
- smoke-tests `curl -fsSL https://dl.ace-base.cc/aid/install.sh | sh`

To backfill a release that was created before the workflow existed, dispatch
it by hand:

```sh
gh workflow run release-distribution.yml -f tag=v2.2.2
```

Verify after the stable run:

```sh
curl -fsSL https://dl.ace-base.cc/aid/v2.2.2/SHA256SUMS
curl -fsSL https://dl.ace-base.cc/aid/install.sh | sh && aid --version
brew install tab-gl/tap/aid && aid --version        # 2.2.2
# apt:
echo "deb [signed-by=/etc/apt/keyrings/ace-base.gpg] https://dl.ace-base.cc/apt stable main" | sudo tee /etc/apt/sources.list.d/aid.list
sudo apt update && sudo apt install aid && aid --version
```

## Version-drift rules

1. Channels are bumped **only** by the `release-distribution.yml` run for the
   tag being released — never by hand.
2. `stage_release.sh --expect-version` blocks staging binaries whose
   `--version` doesn't match the tag; `verify-tag` blocks mismatched tags
   vs `Cargo.toml` (the crate version stays the single version constant).
3. Hotfixes are new tags (`v2.1.1`), never in-place channel edits.
4. If a channel bump fails midway, re-run `release-distribution.yml` for the
   same tag — every upload overwrites the same keys, and
   `update_distribution.py` leaves the tap/bucket untouched when the entry is
   already current.
