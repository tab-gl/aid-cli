#!/usr/bin/env bash
# Stage all built platform binaries, generate/verify SHA256SUMS, and assemble + verify
# the @tab-gl/aid-cli npm package directory.
#
# Usage: stage_release.sh <dist_dir> <release_dir> <npm_pkg_dir> [--expect-version <x.y.z>]

set -euo pipefail

dist_dir="${1:?missing dist_dir}"
release_dir="${2:?missing release_dir}"
npm_dir="${3:?missing npm_pkg_dir}"
expect_version=""
if [ "${4:-}" = "--expect-version" ]; then
  expect_version="${5:?missing expected version}"
fi

# target | npm os | npm arch | executable name
TARGETS=(
  "x86_64-unknown-linux-gnu:linux:x64:aid"
  "aarch64-unknown-linux-gnu:linux:arm64:aid"
  "armv7-unknown-linux-gnueabihf:linux:arm32:aid"
  "x86_64-pc-windows-msvc:win32:x64:aid.exe"
  "aarch64-pc-windows-msvc:win32:arm64:aid.exe"
  "aarch64-apple-darwin:darwin:arm64:aid"
  "x86_64-apple-darwin:darwin:x64:aid"
  "aarch64-linux-android:android:arm64:aid"
  "armv7-linux-androideabi:android:arm32:aid"
  "x86_64-linux-android:android:x64:aid"
)

rm -rf "$release_dir"
mkdir -p "$release_dir"

for entry in "${TARGETS[@]}"; do
  IFS=: read -r target os arch exe <<<"$entry"
  src="$dist_dir/aid-$target/$exe"
  if [ ! -f "$src" ]; then
    echo "Missing built binary: $src" >&2
    exit 1
  fi
  if [ ! -s "$src" ]; then
    echo "Built binary is empty: $src" >&2
    exit 1
  fi

  if [ "$exe" = "aid.exe" ]; then
    out_name="aid-$target.exe"
  else
    out_name="aid-$target"
  fi
  cp "$src" "$release_dir/$out_name"
  chmod 0755 "$release_dir/$out_name"

  mkdir -p "$npm_dir/$os/$arch"
  cp "$src" "$npm_dir/$os/$arch/$exe"
  chmod 0755 "$npm_dir/$os/$arch/$exe"
done

chmod 0755 "$npm_dir/bin/aid.js"

(
  cd "$release_dir"
  LC_ALL=C ls -1 aid-* | xargs sha256sum > SHA256SUMS
  sha256sum -c SHA256SUMS
  echo "=== Release asset sizes ==="
  stat -c '%s %n' aid-* SHA256SUMS
)

crate_name="$(grep -m1 '^name' rust/Cargo.toml | cut -d'"' -f2)"
crate_version="$(grep -m1 '^version' rust/Cargo.toml | cut -d'"' -f2)"
pkg_name="$(node -p "require('./$npm_dir/package.json').name")"
pkg_version="$(node -p "require('./$npm_dir/package.json').version")"

if [ "$crate_name" != "aid-cli" ]; then
  echo "Unexpected Cargo crate name: $crate_name (expected aid-cli)" >&2
  exit 1
fi
if [ "$pkg_name" != "@tab-gl/aid-cli" ]; then
  echo "Unexpected npm package name: $pkg_name (expected @tab-gl/aid-cli)" >&2
  exit 1
fi
if [ "$crate_version" != "$pkg_version" ]; then
  echo "Version mismatch: cargo=$crate_version npm=$pkg_version" >&2
  exit 1
fi
if [ -n "$expect_version" ] && [ "$crate_version" != "$expect_version" ]; then
  echo "Version mismatch: tag=$expect_version cargo=$crate_version npm=$pkg_version" >&2
  exit 1
fi

echo "Verified versions: cargo=$crate_name@$crate_version npm=$pkg_name@$pkg_version"

# Verify the npm launcher runs on this Linux x64 host.
node "$npm_dir/bin/aid.js" --version

# Verify npm pack includes every required file and all 10 platform binaries.
pack_tmp="$(mktemp -d)"
trap 'rm -rf "$pack_tmp"' EXIT
tarball="$(cd "$npm_dir" && npm pack --pack-destination "$pack_tmp" --quiet | tail -n 1)"
contents="$(tar -tzf "$pack_tmp/$tarball")"

check_entry() {
  local want="package/$1"
  if ! grep -Fxq "$want" <<<"$contents"; then
    echo "Missing entry in npm tarball: $want" >&2
    exit 1
  fi
}

check_entry "package.json"
check_entry "bin/aid.js"
check_entry "README.md"
check_entry "LICENSE"
for entry in "${TARGETS[@]}"; do
  IFS=: read -r _target os arch exe <<<"$entry"
  check_entry "$os/$arch/$exe"
done

echo "Verified npm tarball: $tarball ($(wc -c < "$pack_tmp/$tarball") bytes, $(wc -l <<<"$contents") files)"
