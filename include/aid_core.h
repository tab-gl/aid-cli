/*
 * aid_core.h — C ABI between the Zig shell and the Rust core (aid-core).
 *
 * Plain types only. Every function returns int32_t status: 0 = OK, 1 = FAIL.
 * Strings returned through `char** out_json` are NUL-terminated UTF-8
 * allocated by aid-core and MUST be released with aid_free().
 * The JSON envelope is {"ok":true,...} on success and the AidError payload
 * ({"ok":false,"error":...,"code":...,"kind":...}) on failure.
 * No terminal output happens inside the ABI; the shell owns all UI.
 */
#ifndef AID_CORE_H
#define AID_CORE_H

#ifdef __cplusplus
extern "C" {
#endif

/* Phase 1 of login: generate PKCE material and build the authorize URL.
 * No network I/O and no listener here; the loopback callback server is bound
 * by aid_login() in phase 2. Envelope: {"ok":true,"issuer","authorize_url",
 * "verifier","state"}. */
int32_t aid_login_prepare(char **out_json);

/* Phase 2 of login: wait for the browser callback, exchange the code, store
 * the session. Pass the phase-1 values (or NULL/empty to run phase 1
 * internally). Envelope: {"ok":true,"issuer","authorize_url"} or
 * {"ok":false,"error":...}. */
int32_t aid_login(const char *authorize_url, const char *verifier,
                  const char *state, char **out_json);

/* Delete the stored session. Idempotent. */
int32_t aid_logout(char **out_json);

/* Fetch /me and return the normalised account payload. */
int32_t aid_me(char **out_json);

/* Force a token refresh using the stored refresh token. */
int32_t aid_refresh(char **out_json);

/* Authenticated API call: method GET/POST/PUT/PATCH/DELETE, API path
 * (e.g. "/apps"), optional JSON body (NULL for none).
 * Envelope: transport/auth failures -> {"ok":false,"error":{...}};
 * a completed HTTP response (including 4xx/5xx) ->
 * {"ok":true,"status":<code>,"body_json":<value|null>,"body_text":<string|null>,
 *  "error_detail":<string|null>}.
 *
 * Read-only diagnostic probes: pass method "PROBE:GET" (used by `aid doctor`).
 * Never refreshes or clears stored tokens; absolute http(s) URLs are probed
 * unauthenticated, API-relative paths get a Bearer header only when a locally
 * valid non-expired token exists; 256 KiB body limit, 5 s deadline, no
 * redirects. "PROBE:GET:FETCH" is the release-lookup form: 2 s deadline,
 * GitHub UA, up to 3 redirects, default body limit.
 * Transport failures -> {"ok":false,"probe_error":"timeout"|"redirect"|
 * "transport"|"body_too_large","message":...} with status FAIL. */
int32_t aid_api_call(const char *method, const char *path,
                     const char *body_json, char **out_json);

/* Read-only inspection of the stored session (no network, no writes). */
int32_t aid_token_status(char **out_json);

/* Update check (network + local cache); respects AIDC_NO_UPDATE_CHECK/CI. */
int32_t aid_update_check(const char *current_version, char **out_json);

/* Release a string returned through an out_json parameter (NULL = no-op). */
void aid_free(char *ptr);

#ifdef __cplusplus
}
#endif

#endif /* AID_CORE_H */
