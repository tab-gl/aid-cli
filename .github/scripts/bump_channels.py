#!/usr/bin/env python3
"""bump_channels.py — update the Homebrew tap formula and Scoop bucket
manifest for a new `aid` release, via the GitHub API.

Both channels download from the PUBLIC dist base (repo stays private; every
install channel must work without auth).

Usage:
  python3 bump_channels.py --version 2.1.0 --base https://dist.../download \
      --sha-linux-x64 ... --sha-linux-arm64 ... --sha-macos-arm64 ... \
      --sha-macos-x64 ... --sha-win-x64 ... \
      --tap-repo tab-gl/homebrew-tap --bucket-repo tab-gl/scoop-bucket \
      --token <gh-token> --tag v2.1.0
"""

import argparse
import base64
import json
import sys
import urllib.request

API = "https://api.github.com"


def api_request(token, method, path, payload=None):
    url = f"{API}{path}"
    body = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=body, method=method)
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("Accept", "application/vnd.github+json")
    req.add_header("Content-Type", "application/json")
    req.add_header("User-Agent", "aid-release-bot")
    try:
        with urllib.request.urlopen(req) as resp:
            data = resp.read()
            return resp.status, json.loads(data) if data else None
    except urllib.error.HTTPError as err:
        return err.code, err.read().decode(errors="replace")


def get_file(token, repo, path, ref=None):
    query = f"?ref={ref}" if ref else ""
    status, data = api_request(token, "GET", f"/repos/{repo}/contents/{path}{query}")
    if status != 200:
        return None, None
    content = base64.b64decode(data["content"]).decode()
    return content, data["sha"]


def put_file(token, repo, path, message, content, sha, branch):
    payload = {
        "message": message,
        "content": base64.b64encode(content.encode()).decode(),
        "branch": branch,
    }
    if sha:
        payload["sha"] = sha
    status, _ = api_request(token, "PUT", f"/repos/{repo}/contents/{path}", payload)
    if status not in (200, 201):
        print(f"Failed to update {repo}:{path} (HTTP {status})", file=sys.stderr)
        sys.exit(1)
    print(f"updated {repo}:{path}")


HOMEBREW_TEMPLATE = """class Aid < Formula
  desc "Ace ID CLI — sign in, manage apps and clients, and run projects"
  homepage "https://github.com/tab-gl/aid-cli"
  version "{version}"
  license "MIT"

  on_macos do
    if Hardware::CPU.arm?
      url "{base}/aid-aarch64-macos"
      sha256 "{sha_macos_arm64}"
    else
      url "{base}/aid-x86_64-macos"
      sha256 "{sha_macos_x64}"
    end
  end

  on_linux do
    if Hardware::CPU.arm? && Hardware::CPU.is_64_bit?
      url "{base}/aid-aarch64-linux"
      sha256 "{sha_linux_arm64}"
    else
      url "{base}/aid-x86_64-linux"
      sha256 "{sha_linux_x64}"
    end
  end

  def install
    bin.install "aid" => "aid"
    bin.install_symlink "aid" => "aidc"
    bin.install_symlink "aid" => "ace-id"
  end

  def caveats
    <<~EOS
      The binary is static; no runtime dependencies beyond TLS certificates.
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/aid --version")
  end
end
"""

SCOOP_TEMPLATE = {
    "$schema": "https://raw.githubusercontent.com/ScoopInstaller/Scoop/master/schema.json",
    "version": "{version}",
    "description": "Ace ID CLI — sign in, manage apps and clients, and run projects.",
    "homepage": "https://github.com/tab-gl/aid-cli",
    "license": "MIT",
    "architecture": {
        "64bit": {
            "url": "{base}/aid-x86_64-windows.exe",
            "hash": "{sha_win_x64}",
            "bin": [["aid-x86_64-windows.exe", "aid"]],
        }
    },
    "notes": "Static binary; no runtime dependencies beyond TLS certificates.",
}


# json template with placeholders needs str.format on the JSON text.
SCOOP_TEMPLATE_STR = json.dumps(SCOOP_TEMPLATE)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--version", required=True)
    ap.add_argument("--base", required=True)
    ap.add_argument("--sha-linux-x64", required=True)
    ap.add_argument("--sha-linux-arm64", required=True)
    ap.add_argument("--sha-macos-arm64", required=True)
    ap.add_argument("--sha-macos-x64", required=True)
    ap.add_argument("--sha-win-x64", required=True)
    ap.add_argument("--tap-repo", default="tab-gl/homebrew-tap")
    ap.add_argument("--bucket-repo", default="tab-gl/scoop-bucket")
    ap.add_argument("--token", required=True)
    ap.add_argument("--tag", required=True)
    args = ap.parse_args()

    values = {
        "version": args.version,
        "base": args.base,
        "sha_macos_arm64": args.sha_macos_arm64,
        "sha_macos_x64": args.sha_macos_x64,
        "sha_linux_arm64": args.sha_linux_arm64,
        "sha_linux_x64": args.sha_linux_x64,
        "sha_win_x64": args.sha_win_x64,
    }

    # Homebrew tap: Formula/aid.rb
    formula = HOMEBREW_TEMPLATE.format(**values)
    old, sha = get_file(args.token, args.tap_repo, "Formula/aid.rb")
    put_file(args.token, args.tap_repo, "Formula/aid.rb",
             f"aid {args.tag}", formula, sha, "main")

    # Scoop bucket: bucket/aid.json
    manifest = json.dumps(
        json.loads(SCOOP_TEMPLATE_STR.format(**values)), indent=2
    ) + "\n"
    old, sha = get_file(args.token, args.bucket_repo, "bucket/aid.json")
    put_file(args.token, args.bucket_repo, "bucket/aid.json",
             f"aid {args.tag}", manifest, sha, "main")


if __name__ == "__main__":
    main()
