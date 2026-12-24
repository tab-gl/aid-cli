#!/usr/bin/env bash
# install.sh — official curl installer for the Ace ID CLI (`aid`).
#
#   curl -fsSL https://dist.tab-gl.dev/aid/install.sh | sh
#
# Downloads the right platform artifact from the PUBLIC release host (no
# auth), verifies the SHA-256 against the published SHA256SUMS, and installs
# to ~/.local/bin/aid (or /usr/local/bin with --system, or TERMUX_PREFIX/bin
# under Termux).
#
# Public host resolution order (repo stays private; artifacts are mirrored to
# a public host — Cloudflare R2/Pages or the public aidc-dist releases repo):
#   1. $AIDC_DIST_BASE        (override, e.g. a Cloudflare R2 bucket domain)
#   2. GitHub release on $AIDC_DIST_REPO (public mirror repo, releases/latest)

set -eu

AIDC_DIST_BASE="${AIDC_DIST_BASE:-https://dist.tab-gl.dev/aid}"
AIDC_DIST_REPO="${AIDC_DIST_REPO:-tab-gl/aidc-dist}"

install_dir() {
  if [ "${AIDC_INSTALL_SYSTEM:-0}" = "1" ]; then
    echo "/usr/local/bin"
  elif [ -n "${TERMUX_PREFIX:-}" ]; then
    echo "$TERMUX_PREFIX/bin"
  elif [ -d "$HOME/.local/bin" ] || [ "${AIDC_INSTALL_USER:-1}" = "1" ]; then
    mkdir -p "$HOME/.local/bin" && echo "$HOME/.local/bin"
  else
    echo "/usr/local/bin"
  fi
}

machine() {
  case "$(uname -m)" in
    x86_64|amd64) echo "x86_64" ;;
    aarch64|arm64) echo "aarch64" ;;
    armv7l|armv7|armv6l) echo "armv7" ;;
    *) echo "unsupported"; return 1 ;;
  esac
}

os_name() {
  case "$(uname -s)" in
    Linux)
      if [ -n "${TERMUX_VERSION:-}" ] || [ -n "${TERMUX_PREFIX:-}" ]; then
        echo "android"
      else
        echo "linux"
      fi
      ;;
    Darwin) echo "macos" ;;
    *) echo "unsupported"; return 1 ;;
  esac
}

artifact_for() {
  local os="$1" arch="$2"
  case "$os" in
    linux) echo "aid-$arch-linux" ;;
    android) echo "aid-$arch-android" ;;
    macos) echo "aid-$arch-macos" ;;
  esac
}

fetch() {
  # fetch <url> <dest>: curl with fallback to wget, following redirects.
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 -o "$2" "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$2" "$1"
  else
    echo "Neither curl nor wget found; install one and retry." >&2
    return 1
  fi
}

main() {
  local os arch artifact
  os="$(os_name)" || { echo "Unsupported OS: $(uname -s)" >&2; exit 1; }
  arch="$(machine)" || { echo "Unsupported machine: $(uname -m)" >&2; exit 1; }
  artifact="$(artifact_for "$os" "$arch")"

  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT

  # Resolve the download base: prefer an explicit base URL, else the public
  # mirror repo's latest release.
  base="${AIDC_DIST_BASE}"
  if [ -z "$base" ]; then
    base="https://github.com/$AIDC_DIST_REPO/releases/latest/download"
  fi

  echo "Downloading aid ($artifact) from $base ..."
  fetch "$base/$artifact" "$tmp/aid"
  fetch "$base/SHA256SUMS" "$tmp/SHA256SUMS" || {
    echo "Could not download SHA256SUMS; refusing to install an unverified binary." >&2
    exit 1
  }

  expected="$(grep " $artifact\$" "$tmp/SHA256SUMS" | awk '{print $1}')"
  if [ -z "$expected" ]; then
    echo "No checksum entry for $artifact in SHA256SUMS." >&2
    exit 1
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$tmp/aid" | awk '{print $1}')"
  elif command -v shasum >/dev/null 2>&1; then
    actual="$(shasum -a 256 "$tmp/aid" | awk '{print $1}')"
  else
    echo "No sha256 tool available; refusing to install an unverified binary." >&2
    exit 1
  fi
  if [ "$actual" != "$expected" ]; then
    echo "Checksum mismatch for $artifact: expected $expected, got $actual." >&2
    exit 1
  fi

  dest_dir="$(install_dir)"
  install -m 0755 "$tmp/aid" "$dest_dir/aid.new"
  mv "$dest_dir/aid.new" "$dest_dir/aid"

  echo "Installed $(aid --version) to $dest_dir/aid"
  case ":$PATH:" in
    *":$dest_dir:"*) ;;
    *) echo "Note: $dest_dir is not on your PATH. Add it to your shell profile." ;;
  esac
}

main "$@"
