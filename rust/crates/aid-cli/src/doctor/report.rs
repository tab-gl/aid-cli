//! Human-readable, copyable diagnostic, and JSON formatting for `aid doctor`.

use serde_json::Value;

use crate::doctor::{DoctorReport, Status};
use crate::terminal::output::{
    bold, dim, faint, glyph, green, heading, is_screen_reader, json_output, red, text,
};
use crate::util::sanitize_terminal_text;

pub fn print_json(report: &DoctorReport) {
    match serde_json::to_value(report) {
        Ok(value) => json_output(&value),
        Err(_) => println!("null"),
    }
}

/// Emit a secret-safe Markdown diagnostic block suitable for bug reports.
pub fn print_copyable_report(report: &DoctorReport) {
    println!("```markdown");
    println!("## Ace ID CLI Diagnostic Report");
    println!("- **CLI version:** {}", report.cli_version);
    println!(
        "- **Platform:** {}/{}",
        std::env::consts::OS,
        std::env::consts::ARCH
    );
    println!("- **Profile:** {}", report.profile);
    println!("- **Generated:** {}", report.generated_at);
    println!("- **Offline:** {}", report.offline);
    let s = &report.summary;
    println!(
        "- **Summary:** {} passed, {} warnings, {} failed, {} skipped ({} total)",
        s.passed, s.warnings, s.failed, s.skipped, s.total
    );
    let notable: Vec<_> = report
        .checks
        .iter()
        .filter(|c| matches!(c.status, Status::Fail | Status::Warning))
        .collect();
    if !notable.is_empty() {
        println!("\n### Findings");
        for check in notable {
            let level = if check.status == Status::Fail {
                "FAIL"
            } else {
                "WARN"
            };
            let msg = sanitize_terminal_text(&check.message, false);
            println!("- `[{level}]` `{}`: {msg}", check.id);
            if let Some(fix) = &check.remediation {
                println!("  - Fix: {}", sanitize_terminal_text(fix, false));
            }
        }
    }
    if !report.planned_repairs.is_empty() && report.repairs.is_empty() {
        println!("\n### Planned repairs (not applied)");
        for item in &report.planned_repairs {
            println!("- `{}` ({}): {}", item.repair_id, item.action, item.summary);
        }
    }
    println!("```");
}

pub fn print_human(report: &DoctorReport, verbose: bool) {
    heading("DOCTOR");
    if report.profile != "default" {
        println!("  {} {}", dim("Profile:"), bold(&report.profile));
    }
    if report.offline {
        println!("  {}", dim("Offline mode: network checks are skipped."));
    }
    if report.dry_run {
        println!("  {}", dim("Dry-run mode: no repairs will be applied."));
    }

    for &category in &report.categories {
        let items: Vec<_> = report
            .checks
            .iter()
            .filter(|check| check.category == category)
            .collect();
        if items.is_empty() {
            continue;
        }

        println!("\n  {}", bold(&category.label().to_uppercase()));
        for check in items {
            let marker = if is_screen_reader() {
                match check.status {
                    Status::Pass => "PASS:".to_string(),
                    Status::Warning => "WARN:".to_string(),
                    Status::Fail => "FAIL:".to_string(),
                    Status::Skipped => "SKIP:".to_string(),
                }
            } else {
                match check.status {
                    Status::Pass => green(glyph("✓", "[ok]")),
                    Status::Warning => bold(glyph("!", "[warn]")),
                    Status::Fail => red(glyph("✗", "[fail]")),
                    Status::Skipped => faint(glyph("–", "[-]")),
                }
            };
            let title = if check.status == Status::Skipped {
                faint(&check.title)
            } else {
                bold(&check.title)
            };
            println!("    {marker} {title}  {}", text(&check.message));

            if verbose && !check.evidence.is_empty() {
                for (key, value) in &check.evidence {
                    println!(
                        "        {} {}",
                        dim(&format!("{key}:")),
                        faint(&format_value(value))
                    );
                }
            }

            if matches!(check.status, Status::Warning | Status::Fail) {
                if let Some(remediation) = &check.remediation {
                    println!("        {} {}", dim("Fix:"), dim(remediation));
                }
            }
        }
    }

    if !report.planned_repairs.is_empty() && report.repairs.is_empty() {
        let label = if report.dry_run {
            "PLANNED REPAIRS (DRY RUN)"
        } else {
            "PLANNED REPAIRS (SKIPPED)"
        };
        println!("\n  {}", bold(label));
        for item in &report.planned_repairs {
            println!(
                "    {} {}  {}",
                dim(&format!("[{}]", item.action)),
                bold(&item.repair_id),
                text(&item.summary)
            );
        }
    }

    if !report.repairs.is_empty() {
        println!("\n  {}", bold("REPAIRS"));
        for repair in &report.repairs {
            let marker = if repair.applied {
                green(glyph("✓", "[ok]"))
            } else {
                red(glyph("✗", "[fail]"))
            };
            println!(
                "    {marker} {}  {}",
                bold(&repair.repair_id),
                text(&repair.message)
            );
        }
    }

    let s = &report.summary;
    println!(
        "\n  {} {} passed, {} warning(s), {} failed, {} skipped ({} total)\n",
        dim("SUMMARY"),
        s.passed,
        s.warnings,
        s.failed,
        s.skipped,
        s.total
    );
}

fn format_value(value: &Value) -> String {
    match value {
        Value::String(s) => s.clone(),
        Value::Null => "null".to_string(),
        other => other.to_string(),
    }
}
