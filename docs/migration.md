---
title: Migration Guide
description: Migrate from legacy ace-id-cli (v1) and ace-id-sdk to @tab-gl/aid-cli v2.1.0 and ace-id without losing auth.
sidebar_position: 8
---

# Migrating to `2.1.0`

## Migrating from `ace-id-cli` (v1) to `@tab-gl/aid-cli`

v1 and v2 both store default sessions in `<config_dir>/aidc/tokens.json`, so
your login is preserved automatically.

1. Remove the legacy npm package and install `@tab-gl/aid-cli`:

```bash
npm uninstall -g ace-id-cli
npm install -g @tab-gl/aid-cli
aid --version   # ace-id 2.1.0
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
