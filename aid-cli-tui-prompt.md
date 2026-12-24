# aid-cli TUI/UX prompt (spec + implementation status)

This is the terminal UX contract for the `aid` CLI. Every rule below is
enforced in the Zig shell (`shell/src/`) and verified by tests named in each
section. The Rust core library (`aid-core`) never writes to the terminal.

## 1. Display width

- All wrap/pad/truncate decisions use **display width** (visible columns), not
  byte or codepoint counts: 0 for combining/joiner marks, 2 for East-Asian
  wide and emoji (including ZWJ sequences), 1 otherwise; ANSI CSI sequences
  contribute 0.
- Wrapping never splits an escape sequence or a grapheme cluster
  (`shell/src/term.zig` — `visibleLen`, `wrapText`, `padDisplay`, `truncate`).
- Reference widths asserted in unit tests: `日本語` = 6, `👨‍👩‍👧` = 6.

## 2. Colour discipline

Colour is emitted only when **all** of these hold; any one disables it
(`term.zig` — `colorEnabled`, `envDisablesColor`):

- stdout is a TTY;
- `NO_COLOR` is unset;
- `TERM != dumb`;
- `--ascii` / `--screen-reader` not passed.

`COLORTERM=truecolor` rescues a `TERM=dumb` terminal (documented deviation,
keeps the 24-bit palette). Colour is **never the only carrier of meaning**:
every glyph has an ASCII fallback (`glyph()`: `✓/[ok]`, `!/​[warn]`,
`✗/[fail]`, `–/[-]`, `❯/>`, `─/-`).

Verified by golden tests: `help_80_nontty`, `help_80_tty_dumb`,
`help_80_tty_nocolor`, `doctor_env_80_nontty` — all contain **zero** `0x1b`
bytes (`tools/golden/run_golden.py`).

## 3. Tables

`term.table()` (port of aid-core `output.rs::table`):

- bold dim header row, faint rule, wide layout ≥ 72 cols, stacked key/value
  layout below that;
- columns allocated by natural width with header caps and ratio fill;
- header and cells wrap; padding uses display width;
- empty rows print the faint `(empty)` state;
- cells sanitised (control characters stripped) before rendering.

## 4. Select component

`shell/src/select.zig` (port of aid-core `terminal/prompts.rs::select`):

- arrow keys move, **type-to-filter** (labels + descriptions, case-insensitive),
  Enter selects, Esc/Ctrl-C cancels (returns null);
- `j`/`k`/`q` vim keys only when not searchable;
- descriptions shown dimmed next to the label; 12-item sliding window;
- `(no matching entries)` empty state;
- screen-reader / non-raw-mode fallback: numbered list with explicit
  `(default)` marker, `Choose [1-N] or q to cancel (default N)` prompt;
- non-interactive stdin: error `Interactive selection requires a terminal
  (or remove --no-interactive).`

## 5. Confirmation prompts

Explicit `[y/N]` semantics — empty input means **no**; only `y`/`yes`
(case-insensitive) confirms (`term.confirm`, used by `doctor --fix`:
`Apply N planned repair(s)? [y/N]`).

## 6. Signals and cursor

- Cursor show/hide is paired through an RAII-style guard; a panic or early
  return cannot leave the cursor hidden (`term.zig` cursor guard helpers).
- Ctrl-C in raw-mode menus restores the terminal (termios restored in
  `RawModeGuard.dropGuard`) and cancels cleanly.
- Spinner render thread is joined before exit paths print results
  (`spinner.zig` `finish`).

## 7. Spinner / progress

- Spinner and progress animation are **TTY-only on stderr**; disabled with
  non-TTY stderr, `NO_COLOR`, `TERM=dumb`, `--quiet`, `--json`,
  `--screen-reader`.
- Live spinner frames include **elapsed time**: `  ⠋ <message> (2.3s)`.
- Plain fallbacks: screen-reader mode prints `WORKING: <message>` /
  `PROGRESS: <label>` lines; non-TTY prints nothing animated.
- ASCII frames (`-\|/`) under `--ascii`.
- Progress never fakes percentages without a known total (aid-core
  `format_progress_line` contract).

## 8. Doctor output

- Checks grouped by category with bold UPPERCASE headers.
- Status glyphs: `✓` pass, `!` warning, `✗` fail, `–` skipped; screen-reader
  words `PASS:/WARN:/FAIL:/SKIP:`; ASCII fallbacks `[ok]/[warn]/[fail]/[-]`.
- Skipped titles faint; verbose evidence as `key: value` pairs; `Fix:` lines
  dim; trailing `SUMMARY p passed, w warning(s), f failed, s skipped (t total)`.

## 9. Errors

- One line `✗ <message>` on stderr, plus `  Error: <KIND>` where the kind
  carries meaning; **no backtraces, no panics** on any input path.
- Hint lines where remediation exists (e.g. `Close the process listening on
  that port or set AIDC_PORT before running 'aid login'.`).
- Enforced by the fuzzed-argv CI gate (500 vectors, no panics) and by parity
  cases asserting exact stderr bytes.

## 10. Screen-reader mode

`--screen-reader` produces **zero escape codes** and replaces every glyph with
its word form. Golden case `doctor_env_80_sr` asserts zero `0x1b` bytes.

## 11. Buffered writes / cold start

- All stdout writes go through the buffered writer; the buffer is flushed at
  defined points (menu re-render, prompt reads, exit), so animation never
  interleaves with command output and the process stays allocation-light.
- Cold start budget: `aid --version` spawn→exit < 1 ms (min of 200), enforced
  as a CI gate.

## 12. Golden tests

`tools/golden/run_golden.py` runs the real binary under a **pty with a
controlled winsize** and pins byte-exact output:

- widths 40 / 80 / 120 (`help_*`, `doctor_env_*`);
- colour on (pty) and off (non-TTY / `TERM=dumb` / `NO_COLOR`);
- Unicode glyphs and `--ascii` fallbacks;
- `--json` byte-identity (modulo the volatile-value scrubber documented in
  the script header);
- zero-escape assertions for every colour-off/screen-reader case.

Volatile values (ISO-8601 timestamps, the sandboxed `XDG_CONFIG_HOME` path,
the executable path) are scrubbed on both sides: goldens pin **rendering**,
not machine-local data. Cross-implementation identity is the parity harness's
contract (`tools/parity/run_parity.py`).

## 13. Accessibility flags

`--quiet`, `--verbose`, `--no-interactive`, `--json`, `--screen-reader`,
`--ascii` are global; every live/animated/interactive surface checks them.
