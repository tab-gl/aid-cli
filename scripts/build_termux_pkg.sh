#!/usr/bin/env bash
# build_termux_pkg.sh — build Termux (.deb) packages for the released Android
# binaries. Termux packages use $TERMUX_PREFIX=/data/data/com.termux/files/usr
# and are installed with `pkg install ./aid_<ver>_arch.deb` (or dpkg -i).
#
# Usage: build_termux_pkg.sh <release_dir> <version> <out_dir>

set -euo pipefail

release_dir="${1:?missing release_dir}"
version="${2:?missing version}"
out_dir="${3:?missing out_dir}"

TERMUX_ARCHS=(
  "aid-aarch64-android:aarch64"
  "aid-armv7-android:arm"
  "aid-x86_64-android:x86_64"
)

rm -rf "$out_dir"
mkdir -p "$out_dir"

for entry in "${TERMUX_ARCHS[@]}"; do
  IFS=: read -r artifact termux_arch <<<"$entry"
  src="$release_dir/$artifact"
  [ -f "$src" ] || { echo "Missing $src" >&2; exit 1; }

  work="$out_dir/pkg-$termux_arch"
  rm -rf "$work"
  mkdir -p "$work/DEBIAN" "$work/data/data/com.termux/files/usr/bin"
  cp "$src" "$work/data/data/com.termux/files/usr/bin/aid"
  chmod 0755 "$work/data/data/com.termux/files/usr/bin/aid"

  cat >"$work/DEBIAN/control" <<CTRL
Package: aid
Version: $version
Architecture: $termux_arch
Maintainer: Ace ID CLI <support@tab-gl.dev>
Depends: openssl
Description: Ace ID CLI (Termux)
 Command-line client for Ace ID, packaged for Termux. Installs to
 \$PREFIX/bin/aid with the standard Termux prefix paths.
CTRL
  cat >"$work/DEBIAN/postinst" <<'POST'
#!/data/data/com.termux/files/usr/bin/sh
set -e
PREFIX=/data/data/com.termux/files/usr
[ -e "$PREFIX/bin/aidc" ] || ln -s aid "$PREFIX/bin/aidc"
[ -e "$PREFIX/bin/ace-id" ] || ln -s aid "$PREFIX/bin/ace-id"
POST
  chmod 0755 "$work/DEBIAN/postinst"

  deb="$out_dir/aid_${version}_${termux_arch}.deb"
  dpkg-deb --build --root-owner-group "$work" "$deb" >/dev/null
  echo "built $deb"
  rm -rf "$work"
done
