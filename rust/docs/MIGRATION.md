# Migrating from v1 (Node.js) to v2 (Rust)

v1 is discontinued. The `ace-id` npm package was unpublished on 2026-10-17, and its
source was removed from `master` in commit `7520175`. v1's last source is commit
`e6613e5`. v2 is a drop-in replacement: same commands, same flags, same aliases,
same files. There is no data migration step.

## What changes

| | v1 | v2 |
| --- | --- | --- |
| Runtime | Node.js 18+ | none (single binary) |
| Install | `npm install -g ace-id` (unpublished) | `npm install -g @tab-gl/aid-cli`, `cargo install aid-cli --locked`, release binary on `PATH`, or `cargo build --release --locked` |
| Version string | `ace-id 0.1.4` | `ace-id 2.1.0-rc.1` |
| Source location | removed (see `e6613e5`) | `rust/` on `master` |

## Steps

1. Install the v2 binary (see the [README](../README.md#install)).
2. Check the binary:

   ```sh
   aid --version   # ace-id 2.1.0-rc.1
   aid whoami      # uses the existing v1 session, no re-login
   ```

   If `whoami` reports `Not signed in`, run `aid login` once. The session file was
   probably absent or expired, which v1 would also have required.
3. In a linked project, confirm v2 reads the same configuration:

   ```sh
   aid sync --dry-run
   ```

   It should print a plan (or `No metadata changes detected.`) and write nothing.
4. If you installed v1 globally, remove it: `npm uninstall -g ace-id`.

v2 uses the same token file, lock file and project configuration that v1 wrote, so
existing sessions keep working.

## Rolling back

v1 is no longer published. To run it again, build from commit `e6613e5`. Your
tokens and `.aid.json` are untouched by v2, which only writes what v1 would write.

## Versioning

v2 releases use `v2.x.y` (stable) and `v2.x.y-rc.N` (release candidate) tags and
are published as `@tab-gl/aid-cli` on npm (with platform binaries bundled by the
release workflows) and `aid-cli` on crates.io.
