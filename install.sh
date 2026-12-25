#!/bin/sh
# aid installer — downloads the Ace ID CLI binary for this platform,
# verifies it against SHA256SUMS, and installs it.
#
#   curl -fsSL https://dl.ace-base.cc/aid/install.sh | sh
#   curl -fsSL https://dl.ace-base.cc/aid/install.sh | sh -s -- --system
#
# Environment:
#   AID_VERSION       install a specific version (default: latest)
#   AID_INSTALL_DIR   install directory (default: ~/.local/bin, or /usr/local/bin with --system)
#   AID_BASE_URL      artefact base (default: https://dl.ace-base.cc/aid)
set -eu

BASE_URL="${AID_BASE_URL:-https://dl.ace-base.cc/aid}"
INSTALL_DIR="${AID_INSTALL_DIR:-}"
SYSTEM=0

while [ $# -gt 0 ]; do
  case "$1" in
    --system) SYSTEM=1 ;;
    --version)
      [ $# -ge 2 ] || { echo "install.sh: --version needs a value" >&2; exit 2; }
      VERSION="$2"
      shift
      ;;
    --version=*) VERSION="${1#--version=}" ;;
    -h|--help)
      echo "usage: install.sh [--system] [--version <x.y.z>]"
      exit 0
      ;;
    *) echo "install.sh: unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

# --- platform detection -----------------------------------------------------
os="$(uname -s)"
arch="$(uname -m)"

case "$os" in
  Linux)  os=linux ;;
  Darwin) os=darwin ;;
  *)
    echo "install.sh: unsupported OS: $os" >&2
    exit 1
    ;;
esac

case "$arch" in
  x86_64|amd64) arch=x86_64 ;;
  aarch64|arm64) arch=aarch64 ;;
  armv7l|armv7) arch=armv7 ;;
  *)
    echo "install.sh: unsupported architecture: $arch" >&2
    exit 1
    ;;
esac

# Android/Termux reports Linux + aarch64. Android binaries are not published
# yet (the Zig shell needs an NDK build), so say so instead of a 404.
if [ "$os" = linux ] && [ -n "${TERMUX_VERSION:-}" ]; then
  echo "install.sh: Android/Termux builds are not published yet — use 'pkg install aid' once the Termux package is available." >&2
  exit 1
fi

case "$os/$arch" in
  linux/x86_64)   artefact="aid-x86_64-unknown-linux-gnu" ;;
  linux/aarch64)  artefact="aid-aarch64-unknown-linux-gnu" ;;
  linux/armv7)    artefact="aid-armv7-unknown-linux-gnueabihf" ;;
  darwin/aarch64) artefact="aid-aarch64-apple-darwin" ;;
  darwin/x86_64)  artefact="aid-x86_64-apple-darwin" ;;
  *)
    echo "install.sh: no build for $os/$arch (Windows and Android are not published yet)" >&2
    exit 1
    ;;
esac

# --- version ----------------------------------------------------------------
VERSION="${AID_VERSION:-${VERSION:-}}"
if [ -z "$VERSION" ]; then
  VERSION="$(curl -fsSL "$BASE_URL/latest" 2>/dev/null | tr -d '[:space:]' || true)"
fi
if [ -z "$VERSION" ]; then
  echo "install.sh: could not determine the latest version; pass --version <x.y.z>" >&2
  exit 1
fi
VERSION="${VERSION#v}"

# --- install directory ------------------------------------------------------
if [ -z "$INSTALL_DIR" ]; then
  if [ "$SYSTEM" -eq 1 ] || [ "$(id -u)" -eq 0 ]; then
    INSTALL_DIR=/usr/local/bin
  else
    INSTALL_DIR="$HOME/.local/bin"
  fi
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

url="$BASE_URL/v$VERSION/$artefact"
echo "downloading $artefact v$VERSION ..."
curl -fsSL "$url" -o "$tmp/aid"
curl -fsSL "$BASE_URL/v$VERSION/SHA256SUMS" -o "$tmp/SHA256SUMS"

# --- verify -----------------------------------------------------------------
expected="$(awk -v f="$artefact" '$2 == f || $2 == ("*" f) { print $1 }' "$tmp/SHA256SUMS")"
if [ -z "$expected" ]; then
  echo "install.sh: $artefact is not listed in SHA256SUMS" >&2
  exit 1
fi
if command -v sha256sum >/dev/null 2>&1; then
  actual="$(sha256sum "$tmp/aid" | awk '{ print $1 }')"
elif command -v shasum >/dev/null 2>&1; then
  actual="$(shasum -a 256 "$tmp/aid" | awk '{ print $1 }')"
else
  echo "install.sh: no sha256sum or shasum on this system" >&2
  exit 1
fi
if [ "$expected" != "$actual" ]; then
  echo "install.sh: checksum mismatch for $artefact" >&2
  echo "  expected $expected" >&2
  echo "  got      $actual" >&2
  exit 1
fi

# --- install ----------------------------------------------------------------
mkdir -p "$INSTALL_DIR"
if [ "$INSTALL_DIR" = /usr/local/bin ] && [ "$(id -u)" -ne 0 ]; then
  sudo install -m 0755 "$tmp/aid" "$INSTALL_DIR/aid"
else
  install -m 0755 "$tmp/aid" "$INSTALL_DIR/aid"
fi

echo "installed aid v$VERSION to $INSTALL_DIR/aid"
case ":$PATH:" in
  *":$INSTALL_DIR:"*) ;;
  *) echo "note: $INSTALL_DIR is not on your PATH" ;;
esac
"$INSTALL_DIR/aid" --version
