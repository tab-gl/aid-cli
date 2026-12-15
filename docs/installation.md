---
title: Installation
description: Install Ace ID CLI v2.1.0 via npm, Cargo, Homebrew, Scoop, or verified standalone binaries.
sidebar_position: 2
---

# Installation

`aid` `2.1.0` ships prebuilt native binaries for 10 targets (Linux, macOS,
Windows including ARM64, and Android/Termux), plus npm and Cargo packages.

## npm (recommended for JS/TS teams)

```bash
npm install -g @tab-gl/aid-cli
```

Exposes `aid`, `ace-id`, and `aidc` and executes the bundled native binary for
your platform.

## Cargo (from crates.io)

Requires Rust 1.88 or newer:

```bash
cargo install aid-cli --locked
```

## Homebrew (macOS / Linux)

```bash
brew install aid
# Upgrade later:
brew upgrade aid
```

## Scoop (Windows)

```powershell
scoop install aid
# Upgrade later:
scoop update aid
```

## Standalone Verified Binaries

Download the binary for your target along with `SHA256SUMS` from
[GitHub Releases](https://github.com/tab-gl/aid-cli/releases/tag/v2.1.0):

| Platform | Architecture | Asset name |
| --- | --- | --- |
| Linux (glibc) | x86_64 | `aid-x86_64-unknown-linux-gnu` |
| Linux (glibc) | ARM64 | `aid-aarch64-unknown-linux-gnu` |
| Linux (glibc) | ARMv7 | `aid-armv7-unknown-linux-gnueabihf` |
| macOS | Apple Silicon (ARM64) | `aid-aarch64-apple-darwin` |
| macOS | Intel (x86_64) | `aid-x86_64-apple-darwin` |
| Windows | x86_64 | `aid-x86_64-pc-windows-msvc.exe` |
| Windows | ARM64 | `aid-aarch64-pc-windows-msvc.exe` |
| Android (Termux) | ARM64 | `aid-aarch64-linux-android` |
| Android (Termux) | ARMv7 | `aid-armv7-linux-androideabi` |
| Android (Termux) | x86_64 | `aid-x86_64-linux-android` |

### Linux / macOS verification

```bash
ASSET=aid-x86_64-unknown-linux-gnu
curl -fLO "https://github.com/tab-gl/aid-cli/releases/download/v2.1.0/${ASSET}"
curl -fLO "https://github.com/tab-gl/aid-cli/releases/download/v2.1.0/SHA256SUMS"
grep "  ${ASSET}$" SHA256SUMS | sha256sum -c -
chmod +x "${ASSET}"
sudo mv "${ASSET}" /usr/local/bin/aid
```

On macOS, substitute `shasum -a 256 -c -`.

### Android (Termux)

```bash
curl -fL https://github.com/tab-gl/aid-cli/releases/download/v2.1.0/aid-aarch64-linux-android -o "$PREFIX/bin/aid"
chmod +x "$PREFIX/bin/aid"
```

## Verify Installation

```bash
aid --version
# ace-id 2.1.0

aid doctor --offline
```

## Shell Completions

```bash
# Bash
aid completions bash > ~/.local/share/bash-completion/completions/aid

# Zsh
aid completions zsh > ~/.zfunc/_aid

# Fish
aid completions fish > ~/.config/fish/completions/aid.fish

# PowerShell
aid completions powershell | Out-String | Invoke-Expression
```
