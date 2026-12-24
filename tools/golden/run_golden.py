#!/usr/bin/env python3
"""Golden-output tests for the aid Zig shell (display-layer contract).

Runs the binary under a REAL pty with a controlled winsize so width-dependent
rendering (wrap/pad/truncate) is exercised at 40/80/120 columns, plus colour
discipline cases (non-TTY, TERM=dumb, NO_COLOR, --ascii, --screen-reader)
which must contain ZERO escape bytes, and a --json byte-identity case.

Volatile values (wall-clock ISO-8601 timestamps, the config-dir path passed
via XDG_CONFIG_HOME, the executable path) are scrubbed on both the golden and
the live side: goldens pin RENDERING, not machine-local data. Cross-implementation
byte identity (Rust vs Zig) is the parity harness's job.

Usage:
  python3 tools/golden/run_golden.py --binary /abs/path/aid            # verify
  python3 tools/golden/run_golden.py --binary /abs/path/aid --update   # regenerate
"""

import argparse
import os
import pty
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import fcntl
import termios

ISO_TS_RE = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z")
# Matches the sandboxed XDG_CONFIG_HOME path wherever it appears in output.
XDG_RE_TMPL = re.compile(re.escape("__XDG__").replace("__XDG__", r"/tmp/aidc-golden-[0-9a-f]+"))
EXE_PATH_RE = re.compile(r"/[A-Za-z0-9_./@+-]*/aid(?=[\s\"']|$)")


def scrub(text, xdg_dir):
    text = ISO_TS_RE.sub("<iso8601>", text)
    text = text.replace(xdg_dir, "<config-dir>")
    text = EXE_PATH_RE.sub("<exe>", text)
    return text


def run_under_pty(argv, env, cols):
    """Run argv with stdin/stdout/stderr on a pty of the given width.
    Returns (exit_code, combined_output)."""
    master_fd, slave_fd = pty.openpty()
    fcntl.ioctl(slave_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, cols, 0, 0))
    proc = subprocess.Popen(
        argv,
        stdin=slave_fd,
        stdout=slave_fd,
        stderr=slave_fd,
        env=env,
        cwd="/tmp",
        close_fds=True,
    )
    os.close(slave_fd)
    chunks = []
    try:
        while True:
            try:
                data = os.read(master_fd, 65536)
            except OSError:
                break
            if not data:
                break
            chunks.append(data)
    finally:
        os.close(master_fd)
        proc.wait()
    return proc.returncode, b"".join(chunks)


def run_plain(argv, env):
    proc = subprocess.run(argv, env=env, cwd="/tmp", capture_output=True)
    return proc.returncode, proc.stdout + proc.stderr


CASES = [
    # name, argv, env-overrides, tty, cols, fixture, assert_no_esc
    ("version_80_tty",        ["--version"], {}, True, 80, False, False),
    ("help_40_tty",           ["--help"], {}, True, 40, False, False),
    ("help_80_tty",           ["--help"], {}, True, 80, False, False),
    ("help_120_tty",          ["--help"], {}, True, 120, False, False),
    ("help_80_nontty",        ["--help"], {}, False, 80, False, True),
    ("help_80_tty_dumb",      ["--help"], {"TERM": "dumb"}, True, 80, False, True),
    ("help_80_tty_nocolor",   ["--help"], {"NO_COLOR": "1"}, True, 80, False, True),
    ("help_80_tty_ascii",     ["--help", "--ascii"], {}, True, 80, False, False),
    ("doctor_env_80_tty",     ["doctor", "--offline", "--check", "environment"], {}, True, 80, True, False),
    ("doctor_env_40_tty",     ["doctor", "--offline", "--check", "environment"], {}, True, 40, True, False),
    ("doctor_env_120_tty",    ["doctor", "--offline", "--check", "environment"], {}, True, 120, True, False),
    ("doctor_env_80_nontty",  ["doctor", "--offline", "--check", "environment"], {}, False, 80, True, True),
    ("doctor_env_80_ascii",   ["doctor", "--offline", "--check", "environment", "--ascii"], {}, True, 80, True, False),
    ("doctor_env_80_sr",      ["doctor", "--offline", "--check", "environment", "--screen-reader"], {}, True, 80, True, True),
    ("doctor_json_80",        ["doctor", "--offline", "--check", "environment", "--json"], {}, False, 80, True, True),
    ("sdk_status_80_tty",     ["sdk", "status"], {}, True, 80, False, False),
    ("sdk_status_40_tty",     ["sdk", "status"], {}, True, 40, False, False),
    ("migrate_80_tty",        ["migrate", "status"], {}, True, 80, False, False),
    ("completions_80_nontty", ["completions", "bash"], {}, False, 80, False, True),
    ("config_path_nontty",    ["config", "path"], {}, False, 80, False, True),
    ("logout_80_tty",         ["logout"], {}, True, 80, False, False),
]


def build_env(base, xdg_dir, overrides):
    env = dict(base)
    env["XDG_CONFIG_HOME"] = xdg_dir
    env.pop("COLORTERM", None)
    env.pop("NO_COLOR", None)
    env.pop("AIDC_PROFILE", None)
    env.update(overrides)
    return env


def prepare_fixture(tty_fixtures):
    base = tempfile.mkdtemp(prefix="aidc-golden-")
    if tty_fixtures:
        # A config dir with something to report on: valid-looking layout.
        os.makedirs(os.path.join(base, "aidc"), mode=0o700, exist_ok=True)
    return base


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--binary", required=True, help="absolute path to the aid binary")
    ap.add_argument("--update", action="store_true", help="regenerate goldens instead of verifying")
    args = ap.parse_args()
    binary = os.path.abspath(args.binary)
    if not os.path.isfile(binary):
        print(f"binary not found: {binary}", file=sys.stderr)
        return 2

    expected_dir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "expected")
    base_env = {k: v for k, v in os.environ.items() if k not in ("COLORTERM", "NO_COLOR")}
    base_env.setdefault("TERM", "xterm-256color")

    passed = failed = 0
    for (name, argv, overrides, tty, cols, fixture, no_esc) in CASES:
        xdg = prepare_fixture(fixture)
        try:
            env = build_env(base_env, xdg, overrides)
            if tty:
                code, out_bytes = run_under_pty([binary] + argv, env, cols)
            else:
                code, out_bytes = run_plain([binary] + argv, env)
            out = scrub(out_bytes.decode("utf-8", "replace"), xdg)
            golden_path = os.path.join(expected_dir, name + ".txt")
            if args.update:
                os.makedirs(expected_dir, exist_ok=True)
                with open(golden_path, "w") as fh:
                    fh.write(f"# exit={code}\n" + out)
                print(f"[WROTE] {name} (exit={code}, {len(out)} chars)")
                passed += 1
                continue
            if not os.path.exists(golden_path):
                print(f"[FAIL] {name}: golden missing (run with --update)")
                failed += 1
                continue
            # newline='' preserves the pty's \r\n line endings exactly.
            with open(golden_path, newline="") as fh:
                raw = fh.read()
            want_code = int(raw.splitlines()[0].split("=")[1])
            want = raw.split("\n", 1)[1]
            problems = []
            if code != want_code:
                problems.append(f"exit {code} != golden {want_code}")
            if out != want:
                problems.append("output differs from golden")
            if no_esc and "\x1b" in out:
                problems.append("escape byte present in colour-off/screen-reader output")
            if problems:
                print(f"[FAIL] {name}: " + "; ".join(problems))
                failed += 1
            else:
                print(f"[PASS] {name}")
                passed += 1
        finally:
            shutil.rmtree(xdg, ignore_errors=True)

    print(f"\n{passed} passed, {failed} failed"
          + (" (goldens regenerated)" if args.update else ""))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
