---
title: Examples
description: Copy-ready CLI recipes for daily development, CI automation, upgrades, and accessibility.
sidebar_position: 7
---

# Workflow Examples

You can also view these offline inside your terminal with `aid examples [topic]`.

## Daily Development

```bash
# Open interactive dashboard & searchable command menu
aid

# Search commands by keyword
aid search pin

# Chain login and listing apps sequentially (stops on first error)
aid login \; aid apps list
```

## Staging & Production Profiles

```bash
aid config profile create prod --issuer https://identity.example.com
aid config profile create staging --issuer https://staging.identity.example.com
aid --profile staging login
aid --profile prod doctor --offline
```

## Safe Diagnostics & Bug Reports

```bash
# Preview exact local repairs without modifying any file
aid doctor --fix --dry-run

# Print a secret-safe Markdown block for GitHub issues
aid doctor --report

# Diagnose corporate proxy, DNS, TLS, and /me reachability
aid network diagnose --timeout 5000
```

## CI & Scripting

```bash
# Zero-ANSI, machine-readable output with structured JSON errors
export AIDC_ERROR_FORMAT=json
export NO_COLOR=1

aid --no-interactive --quiet config validate --json
aid --no-interactive doctor --offline --json
aid --no-interactive cache clean --dry-run --json
```

## Update Channels

```bash
# Check stable releases (default)
aid upgrade --check

# Check prerelease candidates (SemVer 2.0 ordering, excludes drafts)
aid upgrade --channel next --check

# Install a specific version without prompting
aid upgrade --version 2.2.2 --yes
```

## Accessibility

```bash
# ASCII-only glyphs and borders
aid --ascii doctor --offline

# Plain, unstyled screen-reader-friendly output
aid --screen-reader doctor --offline
```
