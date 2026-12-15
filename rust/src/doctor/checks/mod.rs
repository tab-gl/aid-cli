//! Registry mapping each diagnostic category to its read-only checks.

mod auth_net;
mod project_sdk;
mod system;

use crate::doctor::{Category, CheckResult, DoctorContext};

pub fn run_category(ctx: &DoctorContext, category: Category) -> Vec<CheckResult> {
    match category {
        Category::Environment => system::check_environment(ctx),
        Category::Installation => system::check_installation(ctx),
        Category::Auth => auth_net::check_auth(ctx),
        Category::Network => auth_net::check_network(ctx),
        Category::Project => project_sdk::check_project(ctx),
        Category::Sdk => project_sdk::check_sdk(ctx),
        Category::Filesystem => system::check_filesystem(ctx),
        Category::Configuration => system::check_configuration(ctx),
        Category::Updates => auth_net::check_updates(ctx),
    }
}

#[cfg(unix)]
pub(super) fn unix_mode(meta: &std::fs::Metadata) -> u32 {
    use std::os::unix::fs::PermissionsExt;
    meta.permissions().mode() & 0o777
}
