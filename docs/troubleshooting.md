---
title: Troubleshooting
description: Resolve authentication, network, TLS, SDK, and configuration issues using aid doctor and error codes.
sidebar_position: 9
---

# Troubleshooting

Start with a full diagnostic snapshot (strictly read-only):

```bash
aid doctor --verbose
```

When opening an issue, generate a copyable, secret-safe Markdown block:

```bash
aid doctor --report
```

## Repair Preview (`aid doctor --fix`)

Always inspect planned repairs before applying them:

```bash
aid doctor --fix --dry-run
aid doctor --fix          # prompts for confirmation on interactive terminals
aid doctor --fix --yes    # non-interactive approval
```

`aid doctor --fix` only applies safe, reversible local changes (file/directory
permissions, removing leftover `*.tmp` files, and deleting corrupt
`update-check.json`). It refuses symlinks and never deletes `tokens.json`.

## Common Issues & Error Codes

### `AUTH_REQUIRED` / `SESSION_EXPIRED` {#auth}

- Run `aid login` to sign in or refresh your session.
- Confirm you are on the intended profile (`aid config profile current`).

### `NETWORK_ERROR` / `NETWORK_TIMEOUT` {#network}

Run targeted network diagnostics:

```bash
aid network diagnose --timeout 10000
```

- Proxy credentials in `HTTPS_PROXY` / `HTTP_PROXY` are redacted automatically.
- `aid` verifies TLS against bundled `webpki-roots`; corporate TLS-intercepting
  proxies that re-sign traffic with a private CA are not trusted.

### `CONFIG_INVALID` / `INVALID_JSON` {#config}

Validate environment variables, `profiles.json`, proxy URLs, and `.aid.json`:

```bash
aid config validate --json
```

### `SDK_ERROR` {#sdk}

- Check declared vs. installed vs. pinned versions: `aid sdk status`.
- If blocked by `sdk_pin`, run `aid sdk unpin` or pass `--force` to
  `aid sdk upgrade`.
- If `ace-id-sdk` is detected, run `aid migrate status`.
- Reinstall/verify with `aid sdk repair`.

### `CHECKSUM_MISMATCH` {#checksum}

A downloaded standalone CLI binary or Android `.aar` did not match its expected
SHA-256 digest. The existing installation was left untouched. Retry from a
trusted network and confirm no proxy altered the response.

### `CLI_UNKNOWN_COMMAND` {#unknown-command}

Check `aid --help`, `aid search <keyword>`, or `aid menu`.
