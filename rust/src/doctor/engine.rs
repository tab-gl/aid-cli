//! Diagnostic execution engine and repair orchestration.

use std::collections::BTreeSet;

use crate::doctor::{
    checks, repair, Category, CheckResult, DoctorContext, DoctorOptions, DoctorReport,
    RepairResult, Status, Summary, SCHEMA_VERSION,
};

/// Execute all selected diagnostic categories, optionally applying safe repairs.
pub fn run(ctx: &DoctorContext, options: &DoctorOptions) -> DoctorReport {
    let mut results = Vec::new();
    for &category in &options.categories {
        results.extend(checks::run_category(ctx, category));
    }

    let mut repairs: Vec<RepairResult> = Vec::new();
    if options.fix {
        let mut seen = BTreeSet::new();
        let mut repaired_categories = BTreeSet::new();

        for check in &results {
            if !check.repairable || matches!(check.status, Status::Pass | Status::Skipped) {
                continue;
            }
            let Some(repair_id) = check.repair_id.as_deref() else {
                continue;
            };
            if !seen.insert(repair_id.to_string()) {
                continue;
            }
            let outcome = repair::apply(ctx, repair_id, &check.id);
            if outcome.applied {
                repaired_categories.insert(check.category);
            }
            repairs.push(outcome);
        }

        // Re-evaluate only categories where a local repair succeeded, avoiding
        // any duplicate network calls for `network` or `updates`.
        if !repaired_categories.is_empty() {
            let offline_ctx = DoctorContext {
                cwd: ctx.cwd.clone(),
                config_dir: ctx.config_dir.clone(),
                config: ctx.config.clone(),
                offline: true,
                env_snapshot: ctx.env_snapshot.clone(),
            };
            for category in repaired_categories {
                let refreshed = if category == Category::Updates {
                    // Only re-check the local cache entry; preserve the earlier
                    // availability check so we do not make a second request or
                    // overwrite an online result with "skipped".
                    let prior_avail: Option<CheckResult> = results
                        .iter()
                        .find(|c| c.id == "updates.availability")
                        .cloned();
                    let mut items = checks::run_category(&offline_ctx, Category::Updates);
                    if let Some(avail) = prior_avail {
                        if let Some(slot) =
                            items.iter_mut().find(|c| c.id == "updates.availability")
                        {
                            *slot = avail;
                        }
                    }
                    items
                } else {
                    checks::run_category(&offline_ctx, category)
                };
                replace_category(&mut results, category, refreshed);
            }
        }
    }

    let summary = Summary::from_checks(&results);
    DoctorReport {
        schema_version: SCHEMA_VERSION,
        cli_version: crate::cli::version().to_string(),
        generated_at: crate::util::now_iso8601(),
        offline: options.offline,
        categories: options.categories.clone(),
        summary,
        checks: results,
        repairs,
    }
}

fn replace_category(
    results: &mut Vec<CheckResult>,
    category: Category,
    replacement: Vec<CheckResult>,
) {
    let first_idx = results
        .iter()
        .position(|c| c.category == category)
        .unwrap_or(results.len());
    results.retain(|c| c.category != category);
    for (offset, item) in replacement.into_iter().enumerate() {
        results.insert(first_idx + offset, item);
    }
}
