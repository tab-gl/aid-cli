#!/usr/bin/env python3
"""Run a command, echo output to stdout, and emit GitHub Actions annotations on failure."""

import os
import re
import subprocess
import sys

ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")


def escape(text: str) -> str:
    return (
        text.replace("%", "%25")
        .replace("\r", "%0D")
        .replace("\n", "%0A")
    )


def emit(level: str, title: str, text: str) -> None:
    clean = ANSI_RE.sub("", text).strip()
    if not clean:
        return
    # Keep annotations within GitHub's per-step cap (10 per level) and readable size.
    chunk_size = 3200
    max_chunks = 8
    chunks = [clean[i : i + chunk_size] for i in range(0, len(clean), chunk_size)]
    if len(chunks) > max_chunks:
        # Keep the head and tail when output is very large.
        chunks = chunks[:4] + [f"... ({len(chunks) - 7} chunks omitted) ..."] + chunks[-3:]
    for idx, chunk in enumerate(chunks, 1):
        suffix = f" ({idx}/{len(chunks)})" if len(chunks) > 1 else ""
        print(f"::{level} title={title}{suffix}::{escape(chunk)}", flush=True)


def main() -> int:
    if len(sys.argv) < 3 or "--" not in sys.argv:
        print("usage: run_annotated.py <title> [--notice-on-ok] -- <cmd...>", file=sys.stderr)
        return 2
    title = sys.argv[1]
    sep = sys.argv.index("--")
    flags = set(sys.argv[2:sep])
    cmd = sys.argv[sep + 1 :]
    notice_on_ok = "--notice-on-ok" in flags

    env = dict(os.environ)
    env["CARGO_TERM_COLOR"] = "never"
    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        errors="replace",
        env=env,
    )
    if proc.stdout:
        sys.stdout.write(proc.stdout)
        if not proc.stdout.endswith("\n"):
            sys.stdout.write("\n")
        sys.stdout.flush()

    if proc.returncode != 0:
        emit("error", f"{title} (exit {proc.returncode})", proc.stdout or "(no output)")
    elif notice_on_ok:
        emit("notice", title, proc.stdout)
    return proc.returncode


if __name__ == "__main__":
    raise SystemExit(main())
