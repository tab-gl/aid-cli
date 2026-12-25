#!/usr/bin/env python3
"""Rewrite the Homebrew formula and Scoop manifest for a release.

Usage: update_distribution.py <assets_dir> <version> <formula.rb> <aid.json>

Reads the SHA256SUMS in <assets_dir> and writes both files from templates so the
versions and hashes always come from the release that was just published.
"""
import json
import os
import re
import sys

ASSETS, VERSION, FORMULA, MANIFEST = sys.argv[1:5]
BASE = "https://dl.ace-base.cc/aid"


def sha_map(path):
    out = {}
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            digest, name = line.split(None, 1)
            out[name.lstrip("*")] = digest
    return out


sums = sha_map(os.path.join(ASSETS, "SHA256SUMS"))

TARGETS = {
    "mac_arm": "aid-aarch64-apple-darwin",
    "mac_intel": "aid-x86_64-apple-darwin",
    "linux_arm": "aid-aarch64-unknown-linux-gnu",
    "linux_intel": "aid-x86_64-unknown-linux-gnu",
}

# Windows x64 is the published Windows build; ARM64 is not built yet (rust has
# no aarch64-pc-windows-gnu target), so the Scoop manifest is written whenever
# the x64 binary is present and gains an arm64 entry only when that asset exists.
WINDOWS = {
    "win_x64": "aid-x86_64-pc-windows-msvc.exe",
    "win_arm": "aid-aarch64-pc-windows-msvc.exe",
}

missing = [n for n in TARGETS.values() if n not in sums]
if missing:
    sys.exit("missing from SHA256SUMS: " + ", ".join(missing))

have_windows = WINDOWS["win_x64"] in sums
have_windows_arm = WINDOWS["win_arm"] in sums

formula = f'''class Aid < Formula
  desc "Identity CLI for the Ace ID service"
  homepage "https://github.com/tab-gl/aid-cli"
  version "{VERSION}"
  license "MIT"

  on_macos do
    on_arm do
      url "{BASE}/v{VERSION}/{TARGETS["mac_arm"]}"
      sha256 "{sums[TARGETS["mac_arm"]]}"
    end

    on_intel do
      url "{BASE}/v{VERSION}/{TARGETS["mac_intel"]}"
      sha256 "{sums[TARGETS["mac_intel"]]}"
    end
  end

  on_linux do
    on_arm do
      url "{BASE}/v{VERSION}/{TARGETS["linux_arm"]}"
      sha256 "{sums[TARGETS["linux_arm"]]}"
    end

    on_intel do
      url "{BASE}/v{VERSION}/{TARGETS["linux_intel"]}"
      sha256 "{sums[TARGETS["linux_intel"]]}"
    end
  end

  def install
    bin.install Dir["aid-*"].first => "aid"
  end

  test do
    assert_match version.to_s, shell_output("#{{bin}}/aid --version")
  end
end
'''

with open(FORMULA, "w", encoding="utf-8") as fh:
    fh.write(formula)

if not have_windows:
    print(f"wrote {FORMULA} for v{VERSION}; no Windows binaries in this release, "
          f"skipping {MANIFEST}")
    sys.exit(0)

manifest_arch = {
    "64bit": {
        "url": f"{BASE}/v{VERSION}/{WINDOWS['win_x64']}",
        "hash": sums[WINDOWS["win_x64"]],
    },
}
autoupdate_arch = {"64bit": {"url": f"{BASE}/v$version/{WINDOWS['win_x64']}"}}
if have_windows_arm:
    manifest_arch["arm64"] = {
        "url": f"{BASE}/v{VERSION}/{WINDOWS['win_arm']}",
        "hash": sums[WINDOWS["win_arm"]],
    }
    autoupdate_arch["arm64"] = {"url": f"{BASE}/v$version/{WINDOWS['win_arm']}"}

manifest = {
    "version": VERSION,
    "description": "Identity CLI for the Ace ID service",
    "homepage": "https://github.com/tab-gl/aid-cli",
    "license": "MIT",
    "architecture": manifest_arch,
    "bin": [["aid-x86_64-pc-windows-msvc.exe", "aid"]],
    "checkver": {"github": "https://github.com/tab-gl/aid-cli"},
    "autoupdate": {"architecture": autoupdate_arch},
}

with open(MANIFEST, "w", encoding="utf-8") as fh:
    json.dump(manifest, fh, indent=2)
    fh.write("\n")

print(f"wrote {FORMULA} and {MANIFEST} for v{VERSION}")
