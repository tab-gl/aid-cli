#!/usr/bin/env python3
"""Parity harness: byte-identical output contract between the Rust `aid`
binary and the Zig `aid` shell.

Authority order (per task spec):
  1. rust/tests/*.rs              — each case maps to a Zig run or gets a reason
  2. docs CONTRACTS.md/COMMANDS.md — JSON + exit-code checks
  3. rust/docs/V2_1_BASELINE.md   — behaviour baseline
  4. --version / --help / errors  — byte-identical strings

This harness must run on a machine with BOTH binaries built:
  cargo build -p aid-cli --release      (Rust oracle)
  zig build -Drelease -Dcore=true       (Zig shell; needs libaid_core.a)

It cannot execute inside the authoring sandbox (no Rust toolchain — see the
parity report for the host/CI handoff). TLS-bound and live-network cases
skip with a reason instead of failing.

Usage:
  python3 tools/parity/run_parity.py \
      --rust /path/to/rust-aid \
      --zig /path/to/zig-aid \
      [--filter doctor.cache] \
      [--json-out parity-report.json]

Output: pass/fail per case, grouped per command, plus a JSON summary
(parity-report.json) that CI can diff between runs.
"""

import argparse
import difflib
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile

# ---------------------------------------------------------------------------
# Volatile-value scrubbers
# ---------------------------------------------------------------------------
# Some outputs legitimately embed process-local values: the running
# executable's path and wall-clock ISO-8601 timestamps. Those differ between
# two DIFFERENT binaries (rust aid vs zig aid) and between two runs of the
# SAME binary, so they are normalised on both sides before comparison. They
# are environment-derived, not logic-derived, so scrubbing them keeps the
# byte-identity contract about actual command behaviour.

ISO_TS_RE = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z")
EXE_PATH_RE = re.compile(r"/[A-Za-z0-9_./@+-]*/aid(?=[\s\x22']|$)")


def scrub_volatile(text):
    text = ISO_TS_RE.sub("<iso8601>", text)
    text = EXE_PATH_RE.sub("<exe>", text)
    return text


# ---------------------------------------------------------------------------
# Case model
# ---------------------------------------------------------------------------

class Case:
    """One parity case: identical argv + env + cwd fixture -> identical bytes."""

    def __init__(self, case_id, argv, expect_exit, expect_stdout=None,
                 expect_json=None, expect_stderr_contains=None, setup=None,
                 env=None, reason=None, rust_test=None):
        self.case_id = case_id
        self.argv = argv                    # argv AFTER the binary name
        self.expect_exit = expect_exit      # process exit code
        self.expect_stdout = expect_stdout  # exact stdout bytes (None = don't compare)
        self.expect_json = expect_json      # parsed-JSON equality (for --json cases)
        self.expect_stderr_contains = expect_stderr_contains
        self.setup = setup or []            # fixture files: (path, content, mode)
        self.env = env or {}
        self.reason = reason                # set when the case cannot run (live network/TLS)
        self.rust_test = rust_test          # oracle: rust/tests/*.rs test name


def run_case(case, binary, workdir):
    cwd = os.path.join(workdir, case.case_id.replace("/", "_"))
    os.makedirs(cwd, exist_ok=True)
    for rel, content, mode in case.setup:
        path = os.path.join(cwd, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as fh:
            fh.write(content)
        os.chmod(path, mode)

    env = dict(os.environ)
    env["XDG_CONFIG_HOME"] = os.path.join(cwd, "xdg-config")
    env.update(case.env)

    proc = subprocess.run(
        [binary] + case.argv,
        cwd=cwd,
        env=env,
        capture_output=True,
        text=True,
        timeout=60,
    )
    return {
        "exit": proc.returncode,
        "stdout": proc.stdout,
        "stderr": proc.stderr,
        "cwd": cwd,
    }


def compare(case, rust_out, zig_out):
    """Byte-identity contract: same input -> same exit code, same stdout bytes,
    same stderr bytes (volatile exe paths and wall-clock timestamps are
    normalised on both sides first). Returns mismatch descriptions."""
    rust_stdout = scrub_volatile(rust_out["stdout"])
    zig_stdout = scrub_volatile(zig_out["stdout"])
    rust_stderr = scrub_volatile(rust_out["stderr"])
    zig_stderr = scrub_volatile(zig_out["stderr"])
    diffs = []
    if rust_out["exit"] != zig_out["exit"]:
        diffs.append(f"exit: rust={rust_out['exit']} zig={zig_out['exit']}")
    if case.expect_stdout is not None:
        for name, out in (("rust", rust_stdout), ("zig", zig_stdout)):
            if out != case.expect_stdout:
                diffs.append(f"{name} stdout != expected")
    if rust_stdout != zig_stdout:
        diffs.append("stdout bytes differ")
    if rust_stderr != zig_stderr:
        diffs.append("stderr bytes differ")
    if case.expect_json is not None:
        try:
            got = json.loads(zig_stdout)
            if got != case.expect_json:
                diffs.append("zig JSON != expected JSON")
        except json.JSONDecodeError:
            diffs.append("zig stdout is not valid JSON")
    return diffs


# ---------------------------------------------------------------------------
# Case catalogue (maps rust/tests/*.rs + docs/COMMANDS.md onto Blood runs)
# ---------------------------------------------------------------------------

def build_cases():
    cases = []

    # --- cli entry (--version/--help oracle #4) -------------------------------
    cases.append(Case("entry/version", ["--version"], 0, expect_stdout="ace-id 2.1.0\n",
                      rust_test="cli::tests::version_prints_the_crate_version"))
    cases.append(Case("entry/v", ["-v"], 0, expect_stdout="ace-id 2.1.0\n"))
    cases.append(Case("entry/help_exit", ["--help"], 0))
    cases.append(Case("entry/h", ["-h"], 0))
    cases.append(Case("entry/unknown", ["definitely-not-a-command"], 1,
                      rust_test="cli::tests::unknown_commands_are_reported"))
    cases.append(Case("entry/alias_strip", ["ace-id", "--version"], 0,
                      expect_stdout="ace-id 2.1.0\n",
                      rust_test="cli::tests::binary_aliases_are_stripped"))

    # --- doctor (offline surface; auth/network reproduce --offline messages) --
    cases.append(Case("doctor/json", ["doctor", "--json", "--offline"], 0,
                      rust_test="doctor_offline_json"))
    cases.append(Case("doctor/json_fix_dry", ["doctor", "--json", "--offline", "--fix", "--dry-run"], 0))
    cases.append(Case("doctor/check_config", ["doctor", "--offline", "--check", "configuration"], 0))
    cases.append(Case("doctor/check_fs", ["doctor", "--offline", "--check", "filesystem"], 0))
    cases.append(Case("doctor/check_env", ["doctor", "--offline", "--check", "environment"], 0))
    cases.append(Case("doctor/check_install", ["doctor", "--offline", "--check", "installation"], 0))
    cases.append(Case("doctor/unknown_category", ["doctor", "--check", "bogus"], 1,
                      expect_stderr_contains="Unknown doctor category: bogus",
                      rust_test="doctor::tests::unknown_category_is_rejected"))
    cases.append(Case("doctor/permissions_warning", ["doctor", "--offline", "--check", "filesystem"], 0,
                      setup=[(".aid.json", '{"app_id":"app_1","issuer":"https://identity.ace-base.cc"}\n', 0o644)]))

    # --- cache ----------------------------------------------------------------
    cases.append(Case("cache/status_empty", ["cache", "status"], 0))
    cases.append(Case("cache/status_json", ["cache", "status", "--json"], 0))
    cases.append(Case("cache/status_entries", ["cache", "status"], 0,
                      setup=[("xdg-config/aidc/update-check.json",
                              '{"checked_at_ms":1766000000000,"latest":null}', 0o600)]))
    cases.append(Case("cache/clean_dry", ["cache", "clean", "--all", "--dry-run"], 0,
                      setup=[("xdg-config/aidc/stale.tmp", "x", 0o600)]))
    cases.append(Case("cache/clean_json", ["cache", "clean", "--all", "--json"], 0))
    cases.append(Case("cache/unknown_sub", ["cache", "frobnicate"], 1,
                      expect_stderr_contains="Unknown cache subcommand"))
    cases.append(Case("cache/unknown_flag", ["cache", "status", "--nope"], 1,
                      expect_stderr_contains="Unknown flag"))

    # --- logout ----------------------------------------------------------------
    cases.append(Case("logout/help", ["logout", "--help"], 0, expect_stdout="Usage: aid logout\n"))
    cases.append(Case("logout/extra_args", ["logout", "now"], 1,
                      expect_stderr_contains="Usage: aid logout"))
    cases.append(Case("logout/no_session", ["logout"], 0,
                      rust_test="logout_clears_session (rust/tests/commands_logout.rs)"))

    # --- global flags (accessibility contract) --------------------------------
    for flag in ("--quiet", "--verbose", "--no-interactive", "--non-interactive",
                 "--json", "--screen-reader", "--ascii"):
        cases.append(Case(f"globals/flag{flag}", ["--version", flag], 0,
                          expect_stdout="ace-id 2.1.0\n"))
    cases.append(Case("globals/profile_missing_value", ["--profile"], 1,
                      expect_stderr_contains="--profile requires a profile name."))
    cases.append(Case("globals/profile_bad_name", ["--profile", "../escape", "--version"], 1,
                      expect_stderr_contains="Invalid profile name"))

    # --- args parser behaviour (via commands that expose it) ------------------
    cases.append(Case("args/double_dash", ["cache", "status", "--", "--json"], 1,
                      expect_stderr_contains="Unknown flag"))
    cases.append(Case("args/attached_short", ["doctor", "-hy"], 0))

    # --- chaining -------------------------------------------------------------
    cases.append(Case("chain/semicolon", ["--version", ";", "cache", "status"], 0))
    cases.append(Case("chain/double", ["--version", ";;", "--version"], 0))
    cases.append(Case("chain/escaped", ["--version", "\\;", "cache", "status"], 0))

    # --- offline surface added with the Zig port (both binaries must agree) ---
    cases.append(Case("project/list", ["project", "list"], 0))
    cases.append(Case("project/current_unlinked", ["project", "current"], 1))
    cases.append(Case("migrate/status", ["migrate", "status"], 0))
    cases.append(Case("config/path", ["config", "path"], 0))
    cases.append(Case("config/show", ["config", "show"], 0))
    cases.append(Case("config/profile", ["config", "profile"], 0))
    cases.append(Case("completions/bash", ["completions", "bash"], 0))
    cases.append(Case("sdk/status_vanilla", ["sdk", "status"], 0))
    cases.append(Case("sdk/status_build", ["sdk", "status"], 0,
                      setup=[("package.json", '{"name":"p","dependencies":{"ace-id":"^2.0.0"}}', 0o644)]))
    cases.append(Case("doctor/invalid_tokens", ["doctor", "--offline", "--check", "auth"], 0,
                      setup=[("xdg-config/aidc/tokens.json", "{invalid json", 0o600)]))
    cases.append(Case("doctor/repair_plan", ["doctor", "--offline", "--fix", "--dry-run"], 0,
                      setup=[(".aid.json", '{"app_id":"app_1","issuer":"https://identity.ace-base.cc"}\n', 0o644)]))

    # --- intentionally network/live-bound (parity reason recorded) -----------
    blocked = [
        ("login/oauth_flow", "interactive browser + live issuer OAuth"),
        ("setup/wizard", "drives OAuth + network install"),
        ("link/app", "requires authenticated API"),
        ("sync/remote", "requires authenticated API"),
        ("apps/list", "requires authenticated API"),
        ("clients/rotate", "requires authenticated API"),
        ("whoami/session", "requires authenticated API"),
        ("test-auth/probe", "requires authenticated API"),
        ("network/diagnose", "live DNS/TCP/TLS probes"),
        ("upgrade/install", "downloads release over HTTPS (live network)"),
        ("sdk/install", "downloads Android .aar over HTTPS (live network)"),
        ("doctor/online", "live issuer reachability + update availability over HTTPS"),
    ]
    for case_id, reason in blocked:
        cases.append(Case(case_id, [], 0, reason=reason))

    return cases


# ---------------------------------------------------------------------------
# Runner
# ---------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rust", required=True, help="path to the Rust aid binary")
    ap.add_argument("--zig", required=True, help="path to the Zig aid binary")
    ap.add_argument("--filter", default=None)
    ap.add_argument("--json-out", default="parity-report.json")
    args = ap.parse_args()

    with tempfile.TemporaryDirectory(prefix="aid-parity-") as workdir:
        results = []
        passed = failed = skipped = 0
        for case in build_cases():
            if args.filter and args.filter not in case.case_id:
                continue
            if case.reason:
                results.append({"id": case.case_id, "status": "skipped",
                                "reason": case.reason})
                skipped += 1
                continue
            rust_out = run_case(case, args.rust, workdir)
            zig_out = run_case(case, args.zig, workdir)
            diffs = compare(case, rust_out, zig_out)
            status = "pass" if not diffs else "fail"
            if status == "pass":
                passed += 1
            else:
                failed += 1
            results.append({
                "id": case.case_id,
                "status": status,
                "rust_test": case.rust_test,
                "exit": {"rust": rust_out["exit"], "zig": zig_out["exit"]},
                "diffs": diffs,
            })
            mark = "PASS" if status == "pass" else "FAIL"
            print(f"[{mark}] {case.case_id}")
            for d in diffs:
                print(f"       - {d}")
            if any("bytes differ" in d for d in diffs):
                for label in ("stdout", "stderr"):
                    if rust_out[label] != zig_out[label]:
                        show = list(difflib.unified_diff(
                            scrub_volatile(rust_out[label]).splitlines()[:500],
                            scrub_volatile(zig_out[label]).splitlines()[:500],
                            fromfile=f"rust {label}", tofile=f"zig {label}",
                            lineterm=""))
                        cap = 24
                        extra = len(show) - cap
                        for line in show[:cap]:
                            print("       " + line)
                        if extra > 0:
                            print(f"       ... ({extra} more diff lines truncated)")

    print(f"\n{passed} passed, {failed} failed, {skipped} skipped-with-reason")
    with open(args.json_out, "w") as fh:
        json.dump({"passed": passed, "failed": failed, "skipped": skipped,
                   "results": results}, fh, indent=2)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
