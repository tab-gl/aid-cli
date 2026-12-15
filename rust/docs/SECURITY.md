# Security notes

## Threat model

The CLI handles three secrets: the OAuth access token, the refresh token, and (for
confidential clients) the client secret printed once after creation. The assets it
protects are the local session file, the local project configuration, and the
credentials sent to the Ace ID API.

In scope: a hostile network (redirects, slow responses, oversized bodies), another
local process (token file, lock file), a hostile API response (error text injected
into the terminal), and untrusted project content (`.aid.json`, `package.json`).

Out of scope: a compromised local user account or root, a compromised issuer, and
malicious SDK release artifacts (mitigated by pinned hashes, but trust ultimately
rests on the release publisher).

## Controls

| Control | Implementation |
| --- | --- |
| CSPRNG for PKCE and state | `getrandom` (OS entropy) |
| PKCE S256 | SHA-256 over the verifier, base64url without padding |
| State comparison | constant-time equality (`util::constant_time_eq`) |
| Single-use callback | the listener returns as soon as a valid code arrives and is then dropped |
| Loopback only | listener bound to `127.0.0.1`, never `0.0.0.0` |
| No secrets in logs | tokens and `TokenResponse` redact fields in `Debug` impls; error details pass through `sanitize_detail` (Bearer/Basic credentials, 17 sensitive key patterns, and URLs are redacted); `config show` and `doctor` redact proxy userinfo |
| Terminal escape protection | `sanitize_terminal_text` strips ANSI CSI/OSC sequences, C0/C1 controls, and DEL from error details and rendered display output (headers, status messages, fields, tables, boxes) |
| Restrictive permissions | token and `.aid.json` files `0600`, config directory `0700` (POSIX), applied on open file descriptors before atomic replace |
| Atomic writes | temp file + `fsync` + atomic replace, `create_new` so an existing temp file is never reused; on Windows `MoveFileExW(MOVEFILE_REPLACE_EXISTING \| MOVEFILE_WRITE_THROUGH)` retries briefly on transient sharing errors and never removes the existing file on failure |
| Symlink resistance | token, lock, project config, recovery journal, and update cache files are opened with `O_NOFOLLOW` (Unix) / `symlink_metadata` (Windows), regular-file checks, and bounded read caps; `doctor --fix` refuses symlinks |
| Callback concurrency | `CallbackServer` handles concurrent loopback connections via a bounded 8-worker pool (returning `503` when saturated) so a slow client cannot block the browser redirect; responses set strict `Content-Security-Policy` and `Referrer-Policy` headers |
| Refresh race protection | in-process mutex + cross-process lock file + re-read after acquiring the lock |
| URL validation | issuer must be HTTPS (except loopback), with no credentials, query or fragment; API paths are resolved against the issuer origin and containment-checked after normalisation |
| Update notice | one unauthenticated `GET` per day to the release endpoint (`AIDC_UPDATE_URL` must be HTTPS or loopback). No credentials are sent. Only the `tag_name` field is read, validated as `x.y.z`, and cached; nothing is downloaded or executed. Never runs with `--json` or without a terminal. |
| Redirect rejection | every credentialed request (API, token endpoint) uses `redirects(0)`; a 3xx is an error, never followed |
| Bounded redirects for downloads | redirects are followed **manually**: at most 5 hops for the unauthenticated SDK metadata/artifact requests, 0 everywhere else; each hop re-checks the scheme (`https → http` is refused, plain http only between loopback addresses) and drops sensitive headers (`authorization`, `cookie`, `proxy-authorization`, API-key and token headers); across origins only `accept`, `accept-encoding`, `accept-language` and `user-agent` are forwarded, and a body is never resent to another origin; integrity rests on the pinned SHA-256, not on the transport |
| Proxy support | `HTTPS_PROXY`/`HTTP_PROXY` are honoured, `NO_PROXY` respected, and loopback targets are never proxied |
| Issuer pinning | `tokens.json` records its issuer; a session from another issuer is refused instead of being sent to the wrong service |
| Timeouts | one deadline per request covering connect, headers and body reads |
| Bounded bodies | API responses capped at 8 MiB, error details at 4 KiB / 240 chars |
| Artifact verification | Android SDK: release `digest` must equal `sha256:<pin>` **and** the downloaded bytes must hash to the same pin before writing |
| No untrusted execution | the CLI never runs remote content; package installs use the project's own package manager with a fixed package name and no shell |
| Path safety | `paths::ensure_within` refuses writes outside the project directory |

## Reporting a vulnerability

Please report privately to the maintainers rather than opening a public issue.
Include the version (`aid --version`), the platform and a reproduction.

## Residual risks

- The session file is protected by file permissions, not encryption. Anyone who can
  read your home directory can use your session; use full-disk encryption.
- `AIDC_ISSUER` may point at any HTTPS host, and the token store is shared across
  issuers. Pointing the CLI at a different issuer means the same `tokens.json`
  holds a session for that issuer; `sync` refuses to operate on a project linked to
  another issuer, but `login` will overwrite the stored session.
- The session lock is an OS file lock. A crashed or killed holder releases it
  automatically; the lock file is left in place and is harmless.
- **Proxy credentials** from `HTTPS_PROXY`/`HTTP_PROXY` are sent to that proxy only:
  on HTTPS via CONNECT and on plain HTTP by the CLI. They are never sent to the
  origin, on redirects, or into error text. The CLI does not retry a 407, so a proxy
  that rejects the credentials fails with `Request failed (407): …`.
- TLS trust uses the bundled `webpki-roots` set. A TLS-inspecting proxy (corporate
  MITM, some CI sandboxes) fails with `tls connection init failed`; there is no
  `AIDC_CA_BUNDLE` yet. Workaround for the Android SDK: download
  `library-release.aar` manually and place it in `libs/` — `setup`'s inspection
  verifies the pinned hash.
- Terminal escape sequences and C0/C1 control characters are stripped from both
  API error text and formatted CLI output via `sanitize_terminal_text`; still
  treat untrusted remote values with caution when piping `--json` into tools or
  shells.
