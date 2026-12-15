---
title: Getting Started
description: Sign in, run the interactive setup wizard, pin your SDK, and verify health in five minutes.
sidebar_position: 3
---

# Getting Started

## 1. Sign In

Authenticate via browser OAuth 2.0 + PKCE:

```bash
aid login
aid whoami
```

Tokens are saved locally with owner-only permissions (`0600` on Unix) inside
your platform configuration directory (`aid config path`).

## 2. Configure Your Project

### Interactive Wizard (recommended locally)

Inside your application directory:

```bash
aid setup --interactive
```

The wizard detects your framework, checks authentication, guides you through
project name, redirect URI, and OAuth scopes (supporting `Enter` for defaults,
`back` to step backward, and `cancel` to abort), creates the application and
OAuth client, installs or verifies the SDK, and writes `.aid.json`.

### Non-Interactive Setup (CI / scripts)

```bash
aid setup \
  --name my-web-app \
  --redirect http://localhost:3000/callback \
  --scope openid --scope profile --scope email
```

## 3. Inspect or Pin the SDK

```bash
aid sdk status
aid sdk pin 0.2.5
```

JavaScript/TypeScript projects use the `ace-id` npm package.

## 4. Verify Everything

```bash
aid test-auth
aid doctor
```

If you already have an application in Ace ID, attach it directly instead of
creating a new one:

```bash
aid link <app_id>
aid sync --dry-run
```

## 5. Explore Commands

Run `aid` with no arguments in an interactive terminal to open the compact
status dashboard and searchable command launcher, or use:

```bash
aid search proxy
aid examples sdk
```
