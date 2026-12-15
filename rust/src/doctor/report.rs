//! Human-readable and machine-readable formatting for `aid doctor`.

use serde_json::Value;

use crate::doctor::{DoctorReport, Status};
use crate::terminal::output::{bold, dim, faint, green, heading, json_output, red, text};

pub fn print_json(report: &DoctorReport) {
    match serde_json::to_value(report) {
        Ok(value) => json_output(&value),
        Err(_) => println!("null"),
    }
}

pub fn print_human(report: &DoctorReport, verbose: bool) {
    heading("DOCTOR");
    if report.offline {
        println!("  {}", dim("Offline mode: network checks are skipped."));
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
            let marker = match check.status {
                Status::Pass => green("✓"),
                Status::Warning => bold("!"),
                Status::Fail => red("✗"),
                Status::Skipped => faint("–"),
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

    if !report.repairs.is_empty() {
        println!("\n  {}", bold("REPAIRS"));
        for repair in &report.repairs {
            let marker = if repair.applied {
                green("✓")
            } else {
                red("✗")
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
