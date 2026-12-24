//! cli/commands/login.zig — Authorization Code + PKCE against the Ace ID
//! issuer. Port of rust/crates/aid-cli/src/cli/commands/login.rs.
//!
//! Choreography split across the ABI so the shell can print the authorize URL
//! before the core blocks on the browser:
//!   1. aid_login_prepare — PKCE material + authorize URL + loopback bind.
//!   2. shell prints the "Opening browser…" lines and starts the spinner.
//!   3. aid_login — open browser, wait for the callback, exchange, store.
//! Known deviation: the Rust binary updates the spinner text to "Exchanging
//! authorization code for tokens…" between wait and exchange; the single
//! phase-2 call cannot do that mid-flight, so the spinner keeps the waiting
//! text until completion. The success line is identical.

const std = @import("std");
const main_mod = @import("../../main.zig");
const term = @import("../../term.zig");
const errmod = @import("../../err.zig");
const ffi = @import("../../ffi.zig");
const spinner_mod = @import("../../spinner.zig");

const alloc = main_mod.a;

const USAGE = "Usage: aid login";

pub fn run(args: []const []const u8) error{AidFailure, OutOfMemory}!void {
    if (args.len == 1 and (std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h"))) {
        term.println(USAGE);
        return;
    }
    if (args.len != 0) {
        return errmod.failMsg(USAGE);
    }

    // Phase 1: PKCE + authorize URL + bind the loopback listener (the browser
    // cannot arrive before the CLI is listening).
    const prepared = ffi.loginPrepare();
    if (!prepared.ok()) {
        return errmod.fail(errmod.withKind(.general, ffi.errorMessage(prepared.json)));
    }
    const obj = prepared.json.object;
    const authorize_url = if (obj.get("authorize_url")) |v| (if (v == .string) v.string else "") else "";
    const verifier = if (obj.get("verifier")) |v| (if (v == .string) v.string else "") else "";
    const state = if (obj.get("state")) |v| (if (v == .string) v.string else "") else "";

    term.info("Opening browser to sign in…");
    term.info("If it doesn't open automatically, visit:");
    term.println(std.fmt.allocPrint(alloc(), "  {s}\n", .{authorize_url}) catch return);

    var spinner = spinner_mod.Spinner.start("Waiting for you to authorize in the browser…");
    const result = ffi.login(authorize_url, verifier, state);
    if (!result.ok()) {
        spinner.fail();
        return errmod.fail(errmod.withKind(.general, ffi.errorMessage(result.json)));
    }
    spinner.succeed("Signed in. Tokens stored.");
}
