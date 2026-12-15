//! Diagnostic execution engine and repair orchestration.

use std::collections::BTreeSet;

use crate::config::profiles::DEFAULT_PROFILE_NAME;
use crate::doctor::{
    checks, repair, Category, CheckResult, DoctorContext, DoctorOptions, DoctorReport,
    PlannedRepair, RepairResult, Status, Summary, SCHEMA_VERSION,
};
use crate::terminal::{bold, confirm, dim, is_interactive};

/// Collect all distinct planned repairs for failing/warning repairable checks.
pub fn collect_planned_repairs(ctx: &DoctorContext, results: &[CheckResult]) -> Vec<PlannedRepair> {
    let mut seen = BTreeSet::new();
    let mut planned = Vec::new();
    for check in results {
        if !check.repairable || matches!(check.status, Status::Pass | Status::Skipped) {
            continue;
        }
        let Some(repair_id) = check.repair_id.as_deref() else {
            continue;
        };
        if !seen.insert(repair_id.to_string()) {
            continue;
        }
        planned.push(repair::plan(ctx, repair_id, &check.id));
    }
    planned
}

/// Execute all selected diagnostic categories, optionally previewing or applying safe repairs.
pub fn run(ctx: &DoctorContext, options: &DoctorOptions) -> DoctorReport {
    let mut results = Vec::new();
    for &category in &options.categories {
        results.extend(checks::run_category(ctx, category));
    }

    let planned_repairs = if options.fix || options.dry_run {
        collect_planned_repairs(ctx, &results)
    } else {
        Vec::new()
    };

    let mut repairs: Vec<RepairResult> = Vec::new();
    let should_apply = if !options.fix || options.dry_run || planned_repairs.is_empty() {
        false
    } else if options.assume_yes || options.json || !is_interactive() {
        true
    } else {
        println!("\n  {}", bold("PLANNED REPAIRS"));
        for item in &planned_repairs {
            println!(
                "    {} {}  {}",
                dim(&item.action),
                bold(&item.repair_id),
                item.summary
            );
        }
        println!();
        confirm(&format!(
            "  Apply {} planned repair(s)? [y/N] ",
            planned_repairs.len()
        ))
        .unwrap_or(false)
    };

    if should_apply {
        let mut repaired_categories = BTreeSet::new();
        for item in &planned_repairs {
            let outcome = repair::apply(ctx, &item.repair_id, &item.check_id);
            if outcome.applied {
                if let Some(check) = results.iter().find(|c| c.id == item.check_id) {
                    repaired_categories.insert(check.category);
                }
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
    let profile = ctx
        .active_profile()
        .unwrap_or_else(|| DEFAULT_PROFILE_NAME.to_string());
    DoctorReport {
        schema_version: SCHEMA_VERSION,
        cli_version: crate::cli::version().to_string(),
        generated_at: crate::util::now_iso8601(),
        offline: options.offline,
        dry_run: options.dry_run,
        profile,
        categories: options.categories.clone(),
        summary,
        checks: results,
        planned_repairs,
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
