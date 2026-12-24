/*
 * ffi_stub.c — link-time stand-in for the Rust `aid-core` staticlib.
 *
 * Purpose: let the Zig shell link and run end-to-end (call convention,
 * out_json plumbing, envelope parsing, error rendering) on hosts where the
 * Rust toolchain is unavailable — e.g. the dev sandbox. CI and release builds
 * link the real libaid_core.a produced by `cargo build -p aid-core --release`
 * instead; this file is never compiled there.
 *
 * Every string handed out is a static constant, and aid_free is a no-op, so
 * the contract "caller must call aid_free" stays exercised but free() is
 * never called on memory the stub did not allocate.
 *
 * Build (dev only):
 *   gcc -c tools/ffi_stub.c -o /tmp/ffi_stub.o
 *   ar rcs rust/target/release/libaid_core.a /tmp/ffi_stub.o
 *   zig build -Dcore=true
 */

#include <stdint.h>

static const char *STUB_ERROR =
    "{\"ok\":false,\"error\":{\"message\":\"aid-core staticlib not linked "
    "(ffi stub)\",\"kind\":\"internal\"},\"code\":\"stub\",\"kind\":\"internal\"}";

static const char *PREPARE_JSON =
    "{\"ok\":true,\"issuer\":\"https://stub.invalid\","
    "\"authorize_url\":\"https://stub.invalid/authorize?state=stub\","
    "\"verifier\":\"stub-verifier\",\"state\":\"stub-state\"}";

static const char *TOKEN_STATUS_JSON =
    "{\"ok\":true,\"state\":\"missing\",\"path\":\"/stub/tokens.json\"}";

static const char *UPDATE_CHECK_JSON =
    "{\"ok\":true,\"checked\":false,\"reason\":\"disabled\"}";

static const char *LOGOUT_JSON = "{\"ok\":true}";

int32_t aid_login_prepare(char **out_json) { *out_json = (char *)PREPARE_JSON; return 0; }

int32_t aid_login(const char *authorize_url, const char *verifier,
                  const char *state, char **out_json) {
    (void)authorize_url; (void)verifier; (void)state;
    *out_json = (char *)STUB_ERROR;
    return 1;
}

int32_t aid_logout(char **out_json) { *out_json = (char *)LOGOUT_JSON; return 0; }

int32_t aid_me(char **out_json) { *out_json = (char *)STUB_ERROR; return 1; }

int32_t aid_refresh(char **out_json) { *out_json = (char *)STUB_ERROR; return 1; }

int32_t aid_api_call(const char *method, const char *path,
                     const char *body_json, char **out_json) {
    (void)method; (void)path; (void)body_json;
    *out_json = (char *)STUB_ERROR;
    return 1;
}

int32_t aid_token_status(char **out_json) { *out_json = (char *)TOKEN_STATUS_JSON; return 0; }

int32_t aid_update_check(const char *current_version, char **out_json) {
    (void)current_version;
    *out_json = (char *)UPDATE_CHECK_JSON;
    return 0;
}

void aid_free(char *ptr) { (void)ptr; }
