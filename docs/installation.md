---
title: Installation
description: Install Ace ID CLI v2.2.0 with the curl installer, apt, Homebrew, or a verified standalone binary.
sidebar_position: 2
---

# Installation

`aid` ships a binary for 9 targets: Linux (x86_64, ARM64, ARMv7), macOS
(Apple Silicon, Intel), Android/Termux (ARM64, ARMv7, x86_64) and Windows
x86_64. Windows ARM64 is not built yet. npm and Cargo distribution were removed
in 2.2.0.

## curl installer (Linux / macOS)

```sh
curl -fsSL https://dl.ace-base.cc/aid/install.sh | sh
```

Installs to `~/.local/bin`; pass `--system` (or run as root) to install to
`/usr/local/bin`, and `--version <x.y.z>` to pin a version.

## apt (Debian / Ubuntu)

```sh
curl -fsSL https://dl.ace-base.cc/apt/ace-base.gpg | sudo tee /etc/apt/keyrings/ace-base.gpg >/dev/null
echo "deb [signed-by=/etc/apt/keyrings/ace-base.gpg] https://dl.ace-base.cc/apt stable main" | sudo tee /etc/apt/sources.list.d/aid.list
sudo apt update && sudo apt install aid
```

The repo carries `amd64`, `arm64` and `armhf` packages.

## Scoop (Windows)

```powershell
scoop bucket add tab-gl https://github.com/tab-gl/scoop-bucket
scoop install aid
```

## Termux (Android)

```sh
pkg install aid
```

## Homebrew (macOS / Linux)

```sh
brew install tab-gl/tap/aid
# Upgrade later:
brew upgrade aid
```

## Standalone verified binaries

Download the binary for your target along with `SHA256SUMS` from
[GitHub Releases](https://github.com/tab-gl/aid-cli/releases/latest):

| Platform | Architecture | Asset name |
| --- | --- | --- |
| Linux (glibc) | x86_64 | `aid-x86_64-unknown-linux-gnu` |
| Linux (glibc) | ARM64 | `aid-aarch64-unknown-linux-gnu` |
| Linux (glibc) | ARMv7 | `aid-armv7-unknown-linux-gnueabihf` |
| macOS | Apple Silicon (ARM64) | `aid-aarch64-apple-darwin` |
| macOS | Intel (x86_64) | `aid-x86_64-apple-darwin` |
| Android (Termux) | ARM64 | `aid-aarch64-linux-android` |
| Android (Termux) | ARMv7 | `aid-armv7-linux-androideabi` |
| Android (Termux) | x86_64 | `aid-x86_64-linux-android` |
| Windows | x86_64 | `aid-x86_64-pc-windows-msvc.exe` |

```bash
ASSET=aid-x86_64-unknown-linux-gnu
curl -fLO "https://github.com/tab-gl/aid-cli/releases/latest/download/${ASSET}"
curl -fLO "https://github.com/tab-gl/aid-cli/releases/latest/download/SHA256SUMS"
grep "  ${ASSET}$" SHA256SUMS | sha256sum -c -
chmod +x "${ASSET}"
sudo mv "${ASSET}" /usr/local/bin/aid
```

On macOS, substitute `shasum -a 256 -c -`.

## Verify installation

```bash
aid --version
# ace-id 2.2.0

aid doctor --offline
```

## Shell completions

```bash
# Bash
aid completions bash > ~/.local/share/bash-completion/completions/aid

# Zsh
aid completions zsh > ~/.zfunc/_aid

# Fish
aid completions fish > ~/.config/fish/completions/aid.fish
```
