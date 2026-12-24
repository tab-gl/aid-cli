# Release runbook

**Principle: one official release source, multiple installation methods.**
GitHub Releases on this repository is the single source of truth for what
ships. Every other channel (curl installer, apt, Termux, Homebrew, Scoop,
R2 mirror) serves the **same assets, same version, same SHA256SUMS** from the
same release run — a channel is never bumped alone, and versions never differ
across package managers.

`rust/` is the reference implementation and parity oracle — see
[rust/README.md](rust/README.md). It is never released or packaged.

## Prerequisites (provision once, owner-side)

| Item | Purpose |
|---|---|
| Public mirror repo `tab-gl/aidc-dist` (or rename via `AIDC_DIST_REPO`) | Public, no-auth downloads of release assets + the `apt` branch |
| `AIDC_DIST_TOKEN` secret | Fine-grained PAT with `contents:write` on the mirror repo (release create/upload, apt branch push, tap/bucket bumps) |
| `AIDC_TAP_REPO` / `AIDC_SCOOP_REPO` vars (default `tab-gl/homebrew-tap` / `tab-gl/scoop-bucket`) | Where `bump_channels.py` pushes the formula/manifest |
| Optional: `AIDC_R2_BUCKET` var + `AIDC_R2_ACCESS_KEY_ID` / `AIDC_R2_SECRET_ACCESS_KEY` / `AIDC_R2_ENDPOINT` secrets | Cloudflare R2 mirror sync (in addition to the mirror repo) |
| Optional: `AIDC_DIST_BASE` var | Public base URL advertised in release notes / `install.sh` default (e.g. the R2 domain); otherwise the mirror repo's `releases/latest/download` is used |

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

The release workflows build the 10-target matrix
(x86_64/aarch64/armv7 × linux/windows/macos/android triples; Zig shell +
per-triple `libaid_core.a`) and run `.github/scripts/stage_release.sh`,
which refuses to stage missing or non-executable artifacts and enforces
`--expect-version` against the tag. `SHA256SUMS` is generated over the staged
binaries.

Done when: the `build-platforms` job matrix is green and the staged release
contains 10 binaries + `SHA256SUMS`.

### 3. Provision the download mirror

Before the first release: create the public mirror repo, set the secrets/vars
above, and (optionally) point `dist.tab-gl.dev` at the R2 bucket. The mirror
must serve `install.sh`, `aid-*`, and `SHA256SUMS` **without auth** — test
with a clean environment:

```sh
curl -fsSL "$AIDC_DIST_BASE/SHA256SUMS" | head -1
```

### 4. Publish GitHub Release `v2.1.0-rc.1`

Tag and push; `release-candidate.yml` runs CI + the platform matrix,
publishes the GitHub **prerelease** (binaries + `SHA256SUMS`), and mirrors
the same assets to the public host. Prereleases do **not** touch
brew/scoop/apt — package-manager channels serve stable only.

Verify before validation begins:

```sh
gh release view v2.1.0-rc.1 --json assets --jq '.assets[].name'   # 11 assets
sha256sum -c <(gh release download v2.1.0-rc.1 -p SHA256SUMS -O -) --ignore-missing
```

### 5. Connect the package-manager distribution channels

Validate the RC by installing the binary on each platform from the mirror,
then make sure the channel plumbing is in place (create the tap/bucket
repos, the `apt` branch exists with a `dists/` tree, formula/manifests
pointing at the latest stable base URL). The channels stay **connected but
empty of versions** until step 6 — they begin serving `aid` when the stable
release bumps them.

### 6. After validation, publish `v2.1.0`

Tag `v2.1.0`; `release-stable.yml` repeats steps 1–4 (stable release) and in
the **same run** bumps every channel from the same `SHA256SUMS`:

- Homebrew tap (`bump_channels.py` → `Formula/aid.rb`, 4 platform shas)
- Scoop bucket (`bucket/aid.json`, windows sha)
- apt repo (`build_deb_packages.sh` → `.deb`s + `dists/` tree → mirror `apt` branch)
- Termux packages (`build_termux_pkg.sh` → `.deb`s attached to the release)
- `install.sh` + all binaries + `SHA256SUMS` on the public mirror / R2

Because every artifact in that run comes from one `stage_release.sh` staging
and one `SHA256SUMS`, all channels serve the same version by construction.

Verify after the stable run:

```sh
brew install tab-gl/tap/aid && aid --version        # 2.1.0
scoop install aid && aid --version                  # 2.1.0
# apt:
echo "deb $AIDC_DIST_BASE/apt stable main" | sudo tee /etc/apt/sources.list.d/aid.list
sudo apt update && sudo apt install aid && aid --version
# Termux:
pkg install aid && aid --version
# curl installer (Termux/macOS/Linux):
curl -fsSL "$AIDC_DIST_BASE/install.sh" | sh && aid --version
```

## Version-drift rules

1. Channels are bumped **only** by the `release-stable.yml` run for the tag
   being released — never by hand.
2. `stage_release.sh --expect-version` blocks staging binaries whose
   `--version` doesn't match the tag; `verify-tag` blocks mismatched tags
   vs `Cargo.toml` (the crate version stays the single version constant).
3. Hotfixes are new tags (`v2.1.1`), never in-place channel edits.
4. If a channel bump fails midway, re-run the `release-stable.yml` job —
   `bump_channels.py` and the apt branch push are idempotent
   (`--clobber`, "no changes" commits).
