#!/usr/bin/env python3
"""Cold start, `aid doctor`, and one JSON command — Rust binary vs Blood binary.

Companion to tools/parity/run_parity.py; same build prerequisites (both
binaries present). Not executable in the authoring sandbox (blood/PHASE0.md).

Usage:
  python3 blood/bench/bench.py --rust /path/aid-rust --blood /path/aid-blood \
      [--iters 200]
"""

import argparse, json, os, statistics, subprocess, tempfile, time

def timeit(binary, argv, env, cwd, iters):
    samples = []
    for _ in range(iters):
        t0 = time.perf_counter_ns()
        subprocess.run([binary] + argv, env=env, cwd=cwd,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        samples.append((time.perf_counter_ns() - t0) / 1e6)
    return {
        "median_ms": statistics.median(samples),
        "p95_ms": sorted(samples)[int(len(samples) * 0.95) - 1],
        "min_ms": min(samples),
        "max_ms": max(samples),
    }

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rust", required=True)
    ap.add_argument("--blood", required=True)
    ap.add_argument("--iters", type=int, default=200)
    args = ap.parse_args()

    scenarios = {
        "cold_start": ["--version"],
        "doctor": ["doctor", "--offline", "--check", "environment"],
        "json_command": ["cache", "status", "--json"],
    }

    with tempfile.TemporaryDirectory(prefix="aid-bench-") as workdir:
        env = dict(os.environ)
        env["XDG_CONFIG_HOME"] = os.path.join(workdir, "xdg-config")
        rows = {}
        for name, argv in scenarios.items():
            rows[name] = {
                "rust": timeit(args.rust, argv, env, workdir, args.iters),
                "blood": timeit(args.blood, argv, env, workdir, args.iters),
            }

    sizes = {
        "rust_bytes": os.path.getsize(args.rust),
        "blood_bytes": os.path.getsize(args.blood),
    }
    out = {"iterations": args.iters, "scenarios": rows, "binary_sizes": sizes}
    print(json.dumps(out, indent=2))
    with open("bench-results.json", "w") as fh:
        json.dump(out, fh, indent=2)

if __name__ == "__main__":
    main()
