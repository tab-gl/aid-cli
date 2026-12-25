---
title: Migration Guide
description: Migrate from legacy ace-id-cli (v1) and ace-id-sdk to the aid CLI v2.2.2 and the ace-id SDK without losing auth.
sidebar_position: 8
---

# Migrating to `2.2.2`

## Migrating from `ace-id-cli` (v1) to `@tab-gl/aid-cli`

v1 and v2 both store default sessions in `<config_dir>/aidc/tokens.json`, so
your login is preserved automatically.

1. Remove the legacy npm package and install `aid` with the curl installer (or apt, Homebrew, Scoop — see [installation.md](./installation.md)):

```bash
npm uninstall -g ace-id-cli
curl -fsSL https://dl.ace-base.cc/aid/install.sh | sh
aid --version   # ace-id 2.2.2
```

2. Inspect for any legacy binaries, legacy config directories (`ace-id`,
   `ace-id-cli`, `~/.ace-id`), or leftover upgrade temp files:

```bash
aid migrate status
aid migrate apply --dry-run
aid migrate apply
```

### Safety Guarantees

- `aid migrate` is read-only unless `apply` is passed without `--dry-run`.
- Symlinks are refused.
- An existing `aidc/tokens.json` is **never** overwritten.
- Legacy config directories are copied, not deleted.

## Migrating from `ace-id-sdk` to `ace-id`

1. Update `.aid.json` automatically:

```bash
aid migrate apply
```

2. Replace the dependency in `package.json` (use your project's package manager):

```bash
npm uninstall ace-id-sdk && npm install ace-id
# or: pnpm remove ace-id-sdk && pnpm add ace-id
# or: yarn remove ace-id-sdk && yarn add ace-id
# or: bun remove ace-id-sdk && bun add ace-id
```

3. Update import specifiers in your application source from `ace-id-sdk` to
   `ace-id`, then verify:

```bash
aid sdk status
aid doctor
```
