# Ace ID CLI

The Node.js v1 CLI (`ace-id` on npm) has been discontinued and its source removed.

The supported CLI is the Rust v2 implementation in [`rust/`](rust/README.md), distributed as the `aid` binary (aliases `ace-id` and `aidc`).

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
| Scoop | `scoop bucket add tab-gl https://github.com/tab-gl/scoop-bucket; scoop install aid` |

Binaries and `SHA256SUMS` are served from `https://dl.ace-base.cc/aid/v<version>/`.
The npm wrapper and crates.io publishing have been removed.

The Rust CLI release history is documented in [CHANGELOG.md](CHANGELOG.md). Previous Node.js v1 releases are documented separately in [CHANGELOG-v1.md](CHANGELOG-v1.md).

A drop-in documentation bundle (frontmatter Markdown, `meta.json`, `commands.json`, and `search-index.json`) lives in [`docs/`](docs/README.md).

## License

MIT. See [LICENSE](LICENSE).
