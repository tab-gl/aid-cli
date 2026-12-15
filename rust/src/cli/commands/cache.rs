//! `aid cache` — inspect and safely clean supported CLI cache files.
//!
//! Strictly operates on `update-check.json` and leftover `*.tmp` files inside
//! `<config_dir>/aidc`. Never deletes `tokens.json`, `tokens.json.lock`, or `.aid.json`.

use std::fs;
use std::path::PathBuf;

use serde_json::json;

use crate::config::paths;
use crate::error::{AidError, Result};
use crate::terminal::{bold, dim, json_output, success, warn};
use crate::update::CACHE_FILE;

const USAGE: &str = "Usage: aid cache <status|clean> [options]";

pub fn run(argv: &[String]) -> Result<()> {
    let Some(first) = argv.first().map(String::as_str) else {
        print_help();
        return Err(AidError::new(USAGE));
    };
    if matches!(first, "--help" | "-h" | "help") {
        print_help();
        return Ok(());
    }
    let rest = &argv[1..];
    match first {
        "status" => run_status(rest),
        "clean" => run_clean(rest),
        other => Err(AidError::new(format!(
            "Unknown cache subcommand: {other}\n{USAGE}"
        ))),
    }
}

fn print_help() {
    println!(
        "\
{USAGE}

SUBCOMMANDS
  status [--json]                     Show cache entries and byte sizes
  clean [--update] [--all] [--dry-run] [--json]
                                      Remove cached files (never removes tokens or .aid.json)"
    );
}

struct CacheEntry {
    name: String,
    kind: &'static str,
    path: PathBuf,
    bytes: u64,
    is_symlink: bool,
}

fn collect_entries() -> Result<(PathBuf, Vec<CacheEntry>)> {
    let dir = paths::config_dir()?;
    let mut entries = Vec::new();
    let read_dir = match fs::read_dir(&dir) {
        Ok(rd) => rd,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok((dir, entries)),
        Err(err) => {
            return Err(AidError::new(format!(
                "Could not inspect cache directory {}: {err}",
                dir.display()
            )));
        }
    };

    for item in read_dir.flatten() {
        let name = item.file_name().to_string_lossy().to_string();
        let kind = if name == CACHE_FILE {
            "update"
        } else if name.ends_with(".tmp") && name != "tokens.json" && name != "tokens.json.lock" {
            "temp"
        } else {
            continue;
        };
        let path = item.path();
        if let Ok(meta) = fs::symlink_metadata(&path) {
            entries.push(CacheEntry {
                name,
                kind,
                path,
                bytes: if meta.file_type().is_file() {
                    meta.len()
                } else {
                    0
                },
                is_symlink: meta.file_type().is_symlink(),
            });
        }
    }
    entries.sort_by(|a, b| a.name.cmp(&b.name));
    Ok((dir, entries))
}

fn run_status(argv: &[String]) -> Result<()> {
    let mut as_json = false;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("Usage: aid cache status [--json]");
                return Ok(());
            }
            "--json" => as_json = true,
            other => {
                return Err(AidError::new(format!(
                    "Unknown flag for `aid cache status`: {other}\nUsage: aid cache status [--json]"
                )));
            }
        }
    }

    let (dir, entries) = collect_entries()?;
    let total_bytes: u64 = entries.iter().map(|e| e.bytes).sum();

    if as_json {
        let items: Vec<_> = entries
            .iter()
            .map(|e| {
                json!({
                    "name": e.name,
                    "kind": e.kind,
                    "bytes": e.bytes,
                    "symlink": e.is_symlink,
                })
            })
            .collect();
        json_output(&json!({
            "schema_version": 1,
            "directory": dir.display().to_string(),
            "total_bytes": total_bytes,
            "entries": items,
        }));
        return Ok(());
    }

    println!("{}", bold("Ace ID CLI Cache"));
    println!("  {:<12} {}", dim("Directory:"), dir.display());
    println!(
        "  {:<12} {} ({})",
        dim("Entries:"),
        entries.len(),
        crate::terminal::format_bytes(total_bytes)
    );
    for entry in &entries {
        let suffix = if entry.is_symlink { " [symlink]" } else { "" };
        println!(
            "    - {} ({}, {} bytes){suffix}",
            entry.name, entry.kind, entry.bytes
        );
    }
    Ok(())
}

fn run_clean(argv: &[String]) -> Result<()> {
    let mut only_update = false;
    let mut all = false;
    let mut dry_run = false;
    let mut as_json = false;
    for arg in argv {
        match arg.as_str() {
            "--help" | "-h" => {
                println!("Usage: aid cache clean [--update] [--all] [--dry-run] [--json]");
                return Ok(());
            }
            "--update" => only_update = true,
            "--all" => all = true,
            "--dry-run" => dry_run = true,
            "--json" => as_json = true,
            other => {
                return Err(AidError::new(format!(
                    "Unknown flag for `aid cache clean`: {other}\nUsage: aid cache clean [--update] [--all] [--dry-run] [--json]"
                )));
            }
        }
    }
    let clean_all = all || !only_update;

    let (dir, entries) = collect_entries()?;
    let mut removed: Vec<String> = Vec::new();
    let mut skipped: Vec<String> = Vec::new();
    let mut freed_bytes: u64 = 0;

    for entry in entries {
        if !clean_all && entry.kind != "update" {
            continue;
        }
        if entry.is_symlink {
            skipped.push(entry.name);
            continue;
        }
        if dry_run {
            freed_bytes += entry.bytes;
            removed.push(entry.name);
            continue;
        }
        match fs::remove_file(&entry.path) {
            Ok(()) => {
                freed_bytes += entry.bytes;
                removed.push(entry.name);
            }
            Err(err) => {
                skipped.push(format!("{} ({err})", entry.name));
            }
        }
    }

    if as_json {
        json_output(&json!({
            "schema_version": 1,
            "dry_run": dry_run,
            "directory": dir.display().to_string(),
            "removed": removed,
            "skipped": skipped,
            "freed_bytes": freed_bytes,
        }));
        return Ok(());
    }

    if removed.is_empty() {
        success("Cache is already clean.");
    } else if dry_run {
        crate::terminal::info(&format!(
            "Would remove {} cache file(s), reclaiming {} (dry run).",
            removed.len(),
            crate::terminal::format_bytes(freed_bytes)
        ));
    } else {
        success(&format!(
            "Removed {} cache file(s), freed {}.",
            removed.len(),
            crate::terminal::format_bytes(freed_bytes)
        ));
    }
    for name in &skipped {
        warn(&format!("Skipped {name} (symlink or unreadable)."));
    }
    Ok(())
}
