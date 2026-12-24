//! cli/commands/mod.zig — command module namespace (dispatch's import hub).
//! whoami/test-auth/apps/clients live in api_commands.zig; login, logout,
//! cache, config, completions, discover, migrate, project and sdk have their
//! own files. setup/link/sync/network/upgrade are dispatched inline until
//! their ports land (they are the largest interactive/TLS-bound commands).

pub const login = @import("login.zig");
pub const logout = @import("logout.zig");
pub const api_commands = @import("api_commands.zig");
pub const config = @import("config.zig");
pub const cache = @import("cache.zig");
pub const completions = @import("completions.zig");
pub const discover = @import("discover.zig");
pub const migrate = @import("migrate.zig");
pub const project = @import("project.zig");
pub const sdk = @import("sdk.zig");

pub const jsonOnly = api_commands.jsonOnly;
pub const nonEmpty = api_commands.nonEmpty;
pub const valueText = api_commands.valueText;
pub const cell = api_commands.cell;
pub const firstString = api_commands.firstString;
pub const expectObject = api_commands.expectObject;
pub const expectObjectArray = api_commands.expectObjectArray;
pub const stringList = api_commands.stringList;
pub const encodeSegment = api_commands.encodeSegment;
