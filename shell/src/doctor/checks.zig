//! doctor/checks.zig — registry mapping each diagnostic category to its
//! read-only checks. Port of doctor/checks/mod.rs.

pub const system = @import("checks_system.zig");
pub const auth_net = @import("checks_auth_net.zig");
pub const project_sdk = @import("checks_project_sdk.zig");
