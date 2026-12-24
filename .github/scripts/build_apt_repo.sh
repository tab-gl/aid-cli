#!/usr/bin/env bash
# Build the apt repository for a release from the built release assets.
#
# Usage: build_apt_repo.sh <assets_dir> <out_dir> <version>
#
# Expects <assets_dir> to contain aid-<target> binaries (as produced by
# stage_release.sh). Writes a complete apt repo under <out_dir>:
#   pool/main/a/aid/aid_<version>_<arch>.deb
#   dists/stable/main/binary-<arch>/Packages(.gz)
#   dists/stable/Release
set -euo pipefail

assets_dir="${1:?missing assets_dir}"
out_dir="${2:?missing out_dir}"
version="${3:?missing version}"

# Debian arch | release asset name
TARGETS=(
  "amd64:aid-x86_64-unknown-linux-gnu"
  "arm64:aid-aarch64-unknown-linux-gnu"
  "armhf:aid-armv7-unknown-linux-gnueabihf"
)

rm -rf "$out_dir"
mkdir -p "$out_dir/pool/main/a/aid"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

for entry in "${TARGETS[@]}"; do
  arch="${entry%%:*}"
  asset="${entry#*:}"
  src="$assets_dir/$asset"
  if [ ! -f "$src" ]; then
    echo "build_apt_repo: missing asset $src" >&2
    exit 1
  fi

  pkg="$work/$arch/aid"
  mkdir -p "$pkg/DEBIAN" "$pkg/usr/bin"
  install -m 0755 "$src" "$pkg/usr/bin/aid"

  cat > "$pkg/DEBIAN/control" <<EOF
Package: aid
Version: ${version}
Section: utils
Priority: optional
Architecture: ${arch}
Maintainer: The Ace Base <team@ace-base.cc>
Homepage: https://github.com/tab-gl/aid-cli
Description: Ace ID CLI — sign in, manage applications and OAuth clients
EOF

  deb="$out_dir/pool/main/a/aid/aid_${version}_${arch}.deb"
  dpkg-deb --build --root-owner-group "$pkg" "$deb" >/dev/null
done

cd "$out_dir"
for arch in amd64 arm64 armhf; do
  mkdir -p "dists/stable/main/binary-${arch}"
  dpkg-scanpackages --multiversion "pool/main/a/aid" > "dists/stable/main/binary-${arch}/Packages"
  gzip -9 -c "dists/stable/main/binary-${arch}/Packages" > "dists/stable/main/binary-${arch}/Packages.gz"
done

apt-ftparchive release dists/stable > dists/stable/Release

echo "apt repo built in $out_dir"
ls -R dists | head -40
