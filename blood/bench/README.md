# aid Blood benchmarks

Run on a host with both binaries built (see tools/parity/run_parity.py):

    python3 blood/bench/bench.py --rust ./target/release/aid --blood ./blood-out/aid

Scenarios (per the task deliverable):
1. `cold start` — `aid --version` (arg parse + banner-free exit).
2. `aid doctor` — `doctor --offline --check environment` (env/category run).
3. one JSON command — `cache status --json` (parse + JSON output path).

Reports median/p95/min/max wall time per binary over N iterations plus
on-disk binary sizes. Results land in bench-results.json.

STATUS: authored, not yet executed — the sandbox has neither rustc nor
bloodc (blood/PHASE0.md). Numbers must come from a build host.
