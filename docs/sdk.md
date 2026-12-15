---
title: SDK Management
description: Manage the ace-id JavaScript/TypeScript SDK, pin versions per project, and verify Android artifacts.
sidebar_position: 6
---

# SDK Management

## Package Rename (`ace-id-sdk` → `ace-id`)

Starting in `2.1.0`, the canonical JavaScript/TypeScript SDK package is
**`ace-id`** (replacing `ace-id-sdk`). Existing projects that still reference
`ace-id-sdk` are detected automatically by `aid sdk status`, `aid doctor`, and
`aid migrate`.

## Inspecting Status

```bash
aid sdk status
aid sdk status --json
```

Reports detected framework, package manager (`npm`, `pnpm`, `yarn`, or `bun`),
declared vs. installed version, active `sdk_pin`, `legacy_sdk_detected`, and
Android SHA-256 checksum status.

## Installing & Pinning Versions

```bash
# Install the latest SDK (or the version pinned in .aid.json if set)
aid sdk install

# Install an exact version (uses --save-exact / --exact)
aid sdk install 0.2.5

# Pin the project in .aid.json
aid sdk pin 0.2.5

# Remove the pin
aid sdk unpin
```

When `sdk_pin` is set in `.aid.json`:

- `aid sdk install` (with no version argument) installs the pinned version.
- `aid sdk status` and `aid doctor` flag drift if the installed version differs
  from `sdk_pin`.
- `aid sdk upgrade` (alias `aid sdk update`) refuses to upgrade past the pin
  unless you pass `--force` or run `aid sdk unpin`.

## Repairing a Broken SDK

```bash
aid sdk repair
```

Restores missing or mismatched JS dependencies via the detected package manager
or re-downloads and verifies the Android `.aar`.

## Android SDK Verification

Android projects download `library-release.aar` from `tab-gl/aid-sdk` release
`1.1` and verify its pinned SHA-256 digest before placing it in `app/libs/`.
Unverified Android SDK versions are rejected by `aid sdk install <ver>` and
`aid sdk pin <ver>`.
