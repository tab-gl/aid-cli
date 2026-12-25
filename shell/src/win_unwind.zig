//! Windows-only link shims.
//!
//! The Rust `aid-core` staticlib references libgcc's unwinder from its
//! personality routine (`rust_eh_personality`). Zig's windows-gnu target does
//! not ship libgcc, and the shell never unwinds across the C ABI (a Rust panic
//! aborts), so these symbols are never called at runtime — they only satisfy
//! lld-link. `_Unwind_Resume` aborts for the same reason.

const std = @import("std");

export fn _Unwind_SetIP(ctx: ?*anyopaque, ip: usize) void {
    _ = ctx;
    _ = ip;
}

export fn _Unwind_SetGR(ctx: ?*anyopaque, index: c_int, value: usize) void {
    _ = ctx;
    _ = index;
    _ = value;
}

export fn _Unwind_GetIPInfo(ctx: ?*anyopaque, ip_before: *c_int) usize {
    _ = ctx;
    ip_before.* = 0;
    return 0;
}

export fn _Unwind_GetLanguageSpecificData(ctx: ?*anyopaque) ?*anyopaque {
    _ = ctx;
    return null;
}

export fn _Unwind_GetRegionStart(ctx: ?*anyopaque) usize {
    _ = ctx;
    return 0;
}

export fn _Unwind_GetDataRelBase(ctx: ?*anyopaque) usize {
    _ = ctx;
    return 0;
}

export fn _Unwind_GetTextRelBase(ctx: ?*anyopaque) usize {
    _ = ctx;
    return 0;
}

export fn _Unwind_Resume(ctx: ?*anyopaque) noreturn {
    _ = ctx;
    std.process.abort();
}

export fn _GCC_specific_handler(
    exception_record: ?*anyopaque,
    establisher_frame: ?*anyopaque,
    context_record: ?*anyopaque,
    dispatcher_context: ?*anyopaque,
    personality_routine: ?*anyopaque,
) c_int {
    _ = exception_record;
    _ = establisher_frame;
    _ = context_record;
    _ = dispatcher_context;
    _ = personality_routine;
    return 0;
}
