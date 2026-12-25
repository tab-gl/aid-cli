# Ace ID CLI

The Node.js v1 CLI (`ace-id` on npm) has been discontinued and its source removed.
npm distribution and the crates.io `aid-cli` package were removed with it. The
supported CLI is the static `aid` binary built from a Zig shell
([`shell/`](shell)) plus a Rust core library ([`rust/crates/aid-core`](rust/crates/aid-core),
internal-only, never published) exposed over a small C ABI.

## Install

```sh
curl -fsSL https://dl.ace-base.cc/aid/install.sh | sh
```

| Channel | Command |
| --- | --- |
| curl | `curl -fsSL https://dl.ace-base.cc/aid/install.sh \| sh` |
| apt (Debian/Ubuntu) | `deb [signed-by=/etc/apt/keyrings/ace-base.gpg] https://dl.ace-base.cc/apt stable main` → `sudo apt install aid` |
| Termux | `pkg install aid` |
| Homebrew | `brew install tab-gl/tap/aid` |
| Scoop (Windows) | `scoop bucket add tab-gl https://github.com/tab-gl/scoop-bucket; scoop install aid` |

Direct binaries for 9 targets (Linux x64/arm64/armv7, macOS arm64/x64,
Android/Termux arm64/armv7/x64, Windows x64) and their `SHA256SUMS` are
attached to every GitHub release and served from
`https://dl.ace-base.cc/aid/v<version>/`. Windows ARM64 is not built yet.

## Building from source

Pinned toolchains: **Zig 0.14.1** (shell) and **Rust 1.88.0** (core).

```sh
(cd rust && cargo build -p aid-core --release)   # libaid_core.a
(cd shell && zig build -Drelease -Dcore=true)    # static aid binary
```

The Rust CLI release history is documented in [CHANGELOG.md](CHANGELOG.md). Previous Node.js v1 releases are documented separately in [CHANGELOG-v1.md](CHANGELOG-v1.md).

A drop-in documentation bundle (frontmatter Markdown, `meta.json`, `commands.json`, and `search-index.json`) lives in [`docs/`](docs/README.md).

## License

MIT. See [LICENSE](LICENSE).
