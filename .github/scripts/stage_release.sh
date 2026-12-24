#!/usr/bin/env bash
# Stage all built platform binaries, generate/verify SHA256SUMS, and assemble
# the release directory (npm packaging removed: the Zig shell replaced the
# npm-distributed CLI; aid-core stays internal and is never published).
#
# Usage: stage_release.sh <dist_dir> <release_dir> [--expect-version <x.y.z>]
#
# Each target is built by CI as:
#   zig build -Drelease -Dcore=true -Dtarget=<zig-target>
# with a matching libaid_core.a (Rust 1.88.0 staticlib) for that triple.

set -euo pipefail

dist_dir="${1:?missing dist_dir}"
release_dir="${2:?missing release_dir}"
expect_version=""
if [ "${3:-}" = "--expect-version" ]; then
  expect_version="${4:?missing expected version}"
fi

# rust triple | zig target | artifact name
# Release asset names are the published rust triples: they are what install.sh,
# release-distribution.yml (R2 / apt / brew / scoop) and docs/installation.md
# expect, and they match the v2.1.0 release assets.
TARGETS=(
  "x86_64-unknown-linux-gnu:x86_64-linux-gnu:aid-x86_64-unknown-linux-gnu"
  "aarch64-unknown-linux-gnu:aarch64-linux-gnu:aid-aarch64-unknown-linux-gnu"
  "armv7-unknown-linux-gnueabihf:arm-linux-gnueabihf:aid-armv7-unknown-linux-gnueabihf"
  "x86_64-pc-windows-gnu:x86_64-windows-gnu:aid-x86_64-pc-windows-msvc.exe"
  "aarch64-pc-windows-gnu:aarch64-windows-gnu:aid-aarch64-pc-windows-msvc.exe"
  "aarch64-apple-darwin:aarch64-macos-gnu:aid-aarch64-apple-darwin"
  "x86_64-apple-darwin:x86_64-macos-gnu:aid-x86_64-apple-darwin"
  "aarch64-linux-android:aarch64-linux-android:aid-aarch64-linux-android"
  "armv7-linux-androideabi:arm-linux-android:aid-armv7-linux-androideabi"
  "x86_64-linux-android:x86_64-linux-android:aid-x86_64-linux-android"
)

rm -rf "$release_dir"
mkdir -p "$release_dir"

for entry in "${TARGETS[@]}"; do
  IFS=: read -r triple zig_target artifact <<<"$entry"
  src="$dist_dir/aid-$triple/aid"
  if [ ! -f "$src" ]; then
    # Windows artifacts keep the .exe suffix from the zig-out/bin directory.
    src="$dist_dir/aid-$triple/aid.exe"
  fi
  if [ ! -f "$src" ]; then
    echo "Missing built binary: $dist_dir/aid-$triple/{aid,aid.exe}" >&2
    exit 1
  fi
  # Distribution binaries are stripped + statically linked (Zig shell, musl
  # libc carried by the core archive); verify they are executable regular files.
  if [ ! -x "$src" ]; then
    echo "Refusing to stage non-executable artifact: $src" >&2
    exit 1
  fi
  cp "$src" "$release_dir/$artifact"
done

if [ -n "$expect_version" ]; then
  staged_version="$("$release_dir/aid-x86_64-unknown-linux-gnu" --version | awk '{print $NF}')"
  if [ "$staged_version" != "$expect_version" ]; then
    echo "Version mismatch: expected $expect_version, binary reports $staged_version" >&2
    exit 1
  fi
fi

(cd "$release_dir" && sha256sum aid-* > SHA256SUMS.tmp && mv SHA256SUMS.tmp SHA256SUMS)
echo "Staged $(wc -l < "$release_dir/SHA256SUMS") artifacts + SHA256SUMS in $release_dir"
