---
title: Profiles & Projects
description: Isolate credentials across environments with named profiles and switch across registered local projects.
sidebar_position: 5
---

# Named Profiles & Project Registry

## Named Configuration Profiles

Profiles store non-secret overrides (`issuer`, `client_id`, `callback_port`,
`scopes`) in `<config_dir>/profiles.json` and isolate OAuth tokens inside
separate directories:

- `default` profile: `<config_dir>/tokens.json` (unchanged from v1/v2.0)
- Named profile `<name>`: `<config_dir>/profiles/<name>/tokens.json`

### Precedence

1. Explicit environment variables (`AIDC_ISSUER`, `AIDC_CLIENT_ID`, `AIDC_PORT`, ...)
2. Active profile (`--profile <name>` > `AIDC_PROFILE` > `profiles.json` `active`)
3. Built-in defaults

### Common Commands

```bash
# Create a staging profile and activate it
aid config profile create staging \
  --issuer https://staging.identity.example \
  --port 9090 \
  --use

# Sign in only inside the staging profile
aid login

# Run a single command against default without switching
aid --profile default whoami

# Switch back or inspect all profiles
aid config profile list
aid config profile use default

# Delete a profile (add --purge-tokens to remove its token directory)
aid config profile delete staging --purge-tokens
```

Profile names must be lowercase/alphanumeric with `-` or `_`, cannot equal
`default`, and reject path separators or traversal segments.

## Multi-Project Registry

`aid setup` and `aid link` automatically register each project in
`<config_dir>/projects.json`. You can also manage entries manually:

```bash
aid project add ./apps/web --name web
aid project list
aid project current
```

### Switching Projects

Because a child process cannot mutate its parent shell's working directory,
`aid project switch` records the active entry and prints a shell `cd` helper
(or the raw path with `--print-path`):

```bash
aid project switch web
cd "$(aid project switch web --print-path)"
```

### Stale Link Recovery

`aid project list` checks whether each directory exists, contains a valid
`.aid.json`, and matches the active issuer. Switching to a missing or invalid
project is refused unless `--force` is passed. Clean up stale entries with:

```bash
aid project prune --dry-run
aid project prune
```
