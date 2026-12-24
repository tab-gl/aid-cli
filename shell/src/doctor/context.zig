//! doctor/context.zig — shared read-only context supplied to every check.
//! Port of doctor::DoctorContext::from_process.

const std = @import("std");
const main_mod = @import("../main.zig");
const errmod = @import("../err.zig");
const paths = @import("../config/paths.zig");
const config_mod = @import("../config/config.zig");
const profiles = @import("../config/profiles.zig");

const alloc = main_mod.a;

pub const DoctorContext = struct {
    cwd: []const u8,
    /// null when the configuration directory cannot be resolved (Rust Err path).
    config_dir: ?[]const u8,
    config_dir_err: ?[]const u8,
    config: ?config_mod.Config,
    config_err: ?[]const u8,
    offline: bool,
    /// Sorted-by-key environment snapshot (Rust BTreeMap parity).
    env_keys: [][]const u8,
    env_values: [][]const u8,

    pub fn fromProcess(offline: bool) error{AidFailure}!DoctorContext {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = std.fs.cwd().realpath(".", &cwd_buf) catch {
            errmod.last_error = errmod.newError("Could not inspect project directory.");
            return error.AidFailure;
        };

        var config_dir: ?[]const u8 = null;
        var config_dir_err: ?[]const u8 = null;
        if (paths.configDir()) |dir| {
            config_dir = dir;
        } else |_| {
            config_dir_err = if (errmod.last_error) |le| le.message else "unavailable";
        }

        var config: ?config_mod.Config = null;
        var config_err: ?[]const u8 = null;
        if (config_mod.fromEnv()) |cfg| {
            config = cfg;
        } else |_| {
            config_err = if (errmod.last_error) |le| le.message else "invalid configuration";
        }

        // Snapshot the environment, sorted by key (BTreeMap iteration parity).
        var env_map = std.process.getEnvMap(alloc()) catch std.process.EnvMap.init(alloc());
        var keys = std.ArrayList([]const u8).init(alloc());
        var it = env_map.iterator();
        while (it.next()) |entry| {
            keys.append(entry.key_ptr.*) catch @panic("out of memory");
        }
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        var values = std.ArrayList([]const u8).init(alloc());
        for (keys.items) |key| {
            values.append(env_map.get(key).?) catch @panic("out of memory");
        }

        return DoctorContext{
            .cwd = alloc().dupe(u8, cwd) catch cwd,
            .config_dir = config_dir,
            .config_dir_err = config_dir_err,
            .config = config,
            .config_err = config_err,
            .offline = offline,
            .env_keys = keys.items,
            .env_values = values.items,
        };
    }

    pub fn env(self: *const DoctorContext, key: []const u8) ?[]const u8 {
        var lo: usize = 0;
        var hi: usize = self.env_keys.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, self.env_keys[mid], key)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return self.env_values[mid],
            }
        }
        return null;
    }

    pub fn activeProfile(self: *const DoctorContext) ?[]const u8 {
        const dir = self.config_dir orelse return null;
        return profiles.activeNameBestEffort(dir);
    }

    pub fn tokensFile(self: *const DoctorContext) ?[]const u8 {
        const dir = self.config_dir orelse return null;
        const active = self.activeProfile();
        return profiles.tokensFileFor(dir, active);
    }

    pub fn updateCacheFile(self: *const DoctorContext) ?[]const u8 {
        const dir = self.config_dir orelse return null;
        return std.fmt.allocPrint(alloc(), "{s}/update-check.json", .{dir}) catch null;
    }
};
