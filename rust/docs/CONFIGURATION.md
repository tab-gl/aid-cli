# Configuration

## Environment variables

Identical names, defaults and validation as v1.

| Variable | Default | Rules |
| --- | --- | --- |
| `AIDC_ISSUER` | `https://identity.ace-base.cc` | Must be an absolute URL. HTTPS required unless the host is `localhost`, `127.0.0.1` or `[::1]`. No credentials, query string or fragment. Trailing slashes are stripped. |
| `AIDC_CLIENT_ID` | `aidc-cli` | Trimmed; empty means the default. |
| `AIDC_PORT` | `7357` | Integer 1–65535. Also determines `redirect_uri`. |
| `AIDC_SCOPES` | `openid profile email offline_access` | Space-separated, non-empty. |
| `AIDC_CALLBACK_TIMEOUT_MS` | `300000` (5 min) | Positive integer. |
| `AIDC_REFRESH_LEEWAY_MS` | `60000` | Positive integer. |
| `AIDC_REQUEST_TIMEOUT_MS` | `15000` | Positive integer; applies to API calls, token endpoints and SDK downloads, including body reads. |
| `BROWSER` | unset | Command used to open the authorize URL. |
| `NO_COLOR` | unset | Any non-empty value disables colour and spinner animation. |
| `TERM=dumb` | — | Disables colour and spinner animation. |
| `XDG_CONFIG_HOME` | `~/.config` | Base for `aidc/tokens.json` (POSIX). |
| `APPDATA` | `%USERPROFILE%` | Base for `aidc\tokens.json` (Windows). |
| `HTTPS_PROXY` / `HTTP_PROXY` | unset | **v2 only.** Proxy for API, token and SDK requests. `https_proxy`/`http_proxy` are also read (empty uppercase values are ignored). Loopback targets are never proxied. Proxy credentials are sent via `Proxy-Authorization` on plain-HTTP requests (not on HTTPS `CONNECT` tunnels). |
| `NO_PROXY` | unset | **v2 only.** Comma-separated hosts, `host:port`, CIDR blocks, IP addresses, or `*` that bypass the proxy. |
| `AIDC_NO_UPDATE_CHECK` | unset | Set to any value to disable the update notice. The check is also skipped when `CI` is set, on `doctor`/`completions`/`upgrade`/`cache`, when stderr is not a terminal, or with `--json`/`--offline`/`--help`. |
| `AIDC_UPDATE_URL` | `https://api.github.com/repos/tab-gl/aid-cli/releases/latest` | Release metadata endpoint for update notices and `aid upgrade`. Must be HTTPS or `http://127.0.0.1` without credentials. |
| `AIDC_SDK_RELEASE_BASE` | `https://api.github.com/repos/tab-gl/aid-sdk` | **v2 only.** Base URL for the Android SDK release metadata (mirrors / air-gapped installs). Must be HTTPS or `http://127.0.0.1` without credentials. The pinned SHA-256 is still enforced. |
| `AIDC_SDK_INSTALL_TIMEOUT_MS` | `300000` (5 min) | Positive integer timeout for JavaScript package-manager SDK commands. |

Validation errors are reported before any network activity, e.g.:

```text
✗ AIDC_ISSUER must use HTTPS unless it targets localhost.
✗ AIDC_PORT must be an integer between 1 and 65535.
✗ Timeout and refresh-leeway environment values must be positive integers.
```

## Token file

See [`AUTHENTICATION.md`](AUTHENTICATION.md#stored-session). Location, mode and
JSON shape are shared with v1, so both CLIs can use the same session.

v2 adds one key, `"issuer"`, recording which `AIDC_ISSUER` the session belongs to.
v1 ignores and preserves it. A session that records a different issuer is refused
(`The stored session belongs to <issuer>. Run `aid login` …`) instead of being sent
to the wrong service; sessions written by v1 have no `issuer` key and are accepted.

## Project configuration (`.aid.json`)

Written by `setup` and `link` in the current directory; mode `0600`; two-space
JSON with a trailing newline.

```json
{
  "issuer": "https://identity.ace-base.cc",
  "app_id": "app_123",
  "client_id": "client_456",
  "redirect_uri": "http://localhost:3000/callback",
  "scopes": ["openid", "profile", "email", "offline_access"],
  "project_type": "next",
  "framework": "Next.js",
  "sdk": "ace-id-sdk",
  "sdk_path": "libs/library-release.aar",
  "sdk_version": "1.2.3",
  "app_name": "My App",
  "app_description": "…",
  "synced_at": "2026-11-12T09:16:22.737Z"
}
```

| Key | Owner | Notes |
| --- | --- | --- |
| `issuer`, `app_id`, `client_id` | `setup` / `link` | `sync` refuses a project whose issuer differs from the active one |
| `redirect_uri`, `scopes`, `app_name`, `app_description` | `sync` | Only these four are rewritten by `sync` |
| `project_type`, `framework`, `sdk`, `sdk_path`, `sdk_version` | `setup` / `link` | Refreshed by relinking, not by `sync` |
| anything else | you | Preserved verbatim by `sync` and by same-app relinks |

`.aid.json` is ignored by git in this repository (see `.gitignore`).

## Recovery journal (`.aid-setup-recovery.json`)

```json
{
  "issuer": "https://identity.ace-base.cc",
  "app_id": "app_123",
  "client_id": null,
  "created_at": "2026-11-12T09:16:22.737Z",
  "stage": "app-created"
}
```

`stage` is one of `app-created`, `resources-created`, `cleanup-required`. While it
exists, `aid setup` refuses to start; `aid setup --recover` either removes the
leftover resources or, when `.aid.json` already references them, just clears the
journal.

## SDK behaviour

| Project | SDK mode | What `setup` does |
| --- | --- | --- |
| Next.js, Vite, React | `build` | Skips the install when `ace-id-sdk` is already declared in `package.json`; otherwise runs `npm install` / `pnpm add` / `yarn add` / `bun add ace-id-sdk`. |
| Vanilla JavaScript | `manual` | Reports `not applicable`; the SDK is wired by hand. |
| Android (Kotlin/Java) | `android` | Downloads `library-release.aar` from the pinned `tab-gl/aid-sdk` release `1.1`, checks the release digest and the SHA-256 of the bytes, and writes `libs/library-release.aar` (mode 0644). |

A failed SDK step is reported (`SDK setup skipped: …` / `SDK status: install failed`)
and does not abort the rest of setup, matching v1.
