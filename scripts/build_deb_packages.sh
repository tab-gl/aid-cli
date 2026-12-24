#!/usr/bin/env bash
# build_deb_packages.sh — build .deb packages + apt repo metadata for the
# released `aid` binaries (amd64, arm64, armhf) and the Termux packages
# (aarch64/armv7/x86_64 Android).
#
# Usage: build_deb_packages.sh <release_dir> <version> <out_dir>
#
# Debian packages install /usr/bin/aid and are assembled into an apt tree
# (dists/ + pool/) suitable for publishing on any static HTTPS host
# (Cloudflare Pages, the public mirror repo's Pages branch, etc.).

set -euo pipefail

release_dir="${1:?missing release_dir}"
version="${2:?missing version}"
out_dir="${3:?missing out_dir}"

rm -rf "$out_dir"
mkdir -p "$out_dir/pool" "$out_dir/staging"

section="utils"
maintainer="Ace ID CLI <support@tab-gl.dev>"

deb_for() {
  local artifact="$1" deb_arch="$2" name="$3"
  local work="$out_dir/staging/$name"
  rm -rf "$work"
  mkdir -p "$work/DEBIAN" "$work/usr/bin"
  cp "$release_dir/$artifact" "$work/usr/bin/aid"
  chmod 0755 "$work/usr/bin/aid"

  cat >"$work/DEBIAN/control" <<CTRL
Package: aid
Version: $version
Section: $section
Priority: optional
Architecture: $deb_arch
Maintainer: $maintainer
Depends: ca-certificates
Description: Ace ID CLI
 Command-line client for Ace ID: sign in, manage apps and clients, and run
 projects. Static binary; no runtime dependencies beyond TLS certificates.
CTRL
  cat >"$work/DEBIAN/postinst" <<'POST'
#!/bin/sh
set -e
if [ ! -e /usr/bin/aidc ]; then ln -s aid /usr/bin/aidc; fi
if [ ! -e /usr/bin/ace-id ]; then ln -s aid /usr/bin/ace-id; fi
POST
  chmod 0755 "$work/DEBIAN/postinst"

  local deb="$out_dir/pool/aid_${version}_${deb_arch}.deb"
  dpkg-deb --build --root-owner-group "$work" "$deb" >/dev/null
  echo "built $deb"
}

deb_for "aid-x86_64-linux" "amd64" "deb-amd64"
deb_for "aid-aarch64-linux" "arm64" "deb-arm64"
deb_for "aid-armv7-linux" "armhf" "deb-armhf"

# ---- apt repository metadata ------------------------------------------------
if command -v apt-ftparchive >/dev/null 2>&1; then
  cd "$out_dir"
  mkdir -p "dists/stable/main/binary-amd64" "dists/stable/main/binary-arm64" "dists/stable/main/binary-armhf"
  apt-ftparchive packages pool >"dists/stable/main/binary-amd64/Packages"
  cat "dists/stable/main/binary-amd64/Packages" >"dists/stable/main/binary-arm64/Packages" || true
  # Recompute per-arch indexes properly: packages file lists all archs; each
  # arch dir gets the same Packages file (apt filters by Architecture field).
  cp "dists/stable/main/binary-amd64/Packages" "dists/stable/main/binary-arm64/Packages"
  cp "dists/stable/main/binary-amd64/Packages" "dists/stable/main/binary-armhf/Packages"
  gzip -kf "dists/stable/main/binary-amd64/Packages"
  gzip -kf "dists/stable/main/binary-arm64/Packages"
  gzip -kf "dists/stable/main/binary-armhf/Packages"
  for arch in amd64 arm64 armhf; do
    {
      echo "Origin: Ace ID CLI"
      echo "Label: aid"
      echo "Suite: stable"
      echo "Codename: stable"
      echo "Architectures: amd64 arm64 armhf"
      echo "Components: main"
      echo "Description: Ace ID CLI apt repository"
    } >"dists/stable/Release.in"
    apt-ftparchive release -c /dev/null \
      "$(printf 'APT::FTPArchive::Release::Origin "Ace ID CLI";')" >/dev/null 2>&1 || true
    apt-ftparchive release dists/stable >"dists/stable/Release"
    rm -f "dists/stable/Release.in"
  done
  echo "apt tree ready at $out_dir/dists (publish over HTTPS, then:"
  echo "  echo 'deb https://<host>/ stable main' | sudo tee /etc/apt/sources.list.d/aid.list"
  echo "  curl -fsSL https://<host>/KEY.gpg | sudo gpg --dearmor -o /usr/share/keyrings/aid.gpg)"
else
  echo "apt-ftparchive not found; .deb files built, apt index skipped." >&2
fi

rm -rf "$out_dir/staging"
