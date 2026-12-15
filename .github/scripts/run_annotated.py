#!/usr/bin/env python3
"""Run a command, echo output to stdout, and emit GitHub Actions annotations on failure.

Output is captured to a temporary file rather than a pipe so long-lived helper
processes on Windows (such as mspdbsrv.exe) cannot block completion by keeping
an inherited stdout pipe handle open after the command exits.
"""

import os
import re
import subprocess
import sys
import tempfile

ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")


def escape(text: str) -> str:
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def emit(level: str, title: str, text: str) -> None:
    clean = ANSI_RE.sub("", text).strip()
    if not clean:
        return
    # Keep annotations within GitHub's per-step cap (10 per level) and readable size.
    chunk_size = 3200
    max_chunks = 8
    chunks = [clean[i : i + chunk_size] for i in range(0, len(clean), chunk_size)]
    if len(chunks) > max_chunks:
        chunks = chunks[:4] + [f"... ({len(chunks) - 7} chunks omitted) ..."] + chunks[-3:]
    for idx, chunk in enumerate(chunks, 1):
        suffix = f" ({idx}/{len(chunks)})" if len(chunks) > 1 else ""
        print(f"::{level} title={title}{suffix}::{escape(chunk)}", flush=True)


def main() -> int:
    if len(sys.argv) < 3 or "--" not in sys.argv:
        print(
            "usage: run_annotated.py <title> [--notice-on-ok] [--timeout=SECS] -- <cmd...>",
            file=sys.stderr,
        )
        return 2
    title = sys.argv[1]
    sep = sys.argv.index("--")
    raw_flags = sys.argv[2:sep]
    cmd = sys.argv[sep + 1 :]
    notice_on_ok = "--notice-on-ok" in raw_flags
    timeout = None
    for flag in raw_flags:
        if flag.startswith("--timeout="):
            timeout = int(flag.split("=", 1)[1])

    env = dict(os.environ)
    env["CARGO_TERM_COLOR"] = "never"

    fd, log_path = tempfile.mkstemp(prefix="aid-ci-", suffix=".log")
    timed_out = False
    returncode = 1
    try:
        with os.fdopen(fd, "wb") as log_file:
            proc = subprocess.Popen(
                cmd,
                stdout=log_file,
                stderr=subprocess.STDOUT,
                env=env,
            )
            try:
                returncode = proc.wait(timeout=timeout)
            except subprocess.TimeoutExpired:
                timed_out = True
                proc.kill()
                try:
                    proc.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    pass
                returncode = 124
        with open(log_path, "r", encoding="utf-8", errors="replace") as reader:
            output = reader.read()
    finally:
        try:
            os.remove(log_path)
        except OSError:
            pass

    if output:
        sys.stdout.write(output)
        if not output.endswith("\n"):
            sys.stdout.write("\n")
        sys.stdout.flush()

    if timed_out:
        emit("error", f"{title} (timed out after {timeout}s)", output or "(no output)")
    elif returncode != 0:
        emit("error", f"{title} (exit {returncode})", output or "(no output)")
    elif notice_on_ok:
        emit("notice", title, output)
    return returncode


if __name__ == "__main__":
    raise SystemExit(main())
