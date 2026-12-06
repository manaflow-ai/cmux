//! Architecture & compile-budget enforcement scanner for the `cmuxd` v2 workspace.
//!
//! Enforces hard Phase 2 production budgets so `cmuxd` never regresses into v1's
//! bloat, panics, proc-macro leakage, or duplicate runtime crate graphs.

pub mod lockfile;
pub mod manifest;
pub mod scan;

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

/// Hard architectural budgets enforced across `cmuxd/crates/*`.
#[derive(Debug, Clone)]
pub struct BudgetConfig {
    pub max_total_loc: usize,
    pub max_crate_loc: usize,
    pub per_crate_max_loc: BTreeMap<String, usize>,
    pub max_file_lines: usize,
    pub max_async_fn_lines: usize,
    pub max_serde_tagged_variants: usize,
    pub forbid_prod_unwrap_expect: bool,
    pub check_lockfile_duplicates: bool,
}

impl Default for BudgetConfig {
    fn default() -> Self {
        let mut per_crate_max_loc = BTreeMap::new();
        per_crate_max_loc.insert("cmuxd-proto".into(), 3_000);
        per_crate_max_loc.insert("cmuxd-rpc".into(), 5_000);
        per_crate_max_loc.insert("cmuxd-kernel".into(), 8_000);
        per_crate_max_loc.insert("cmuxd-term".into(), 8_000);
        per_crate_max_loc.insert("cmuxd-agent".into(), 8_000);
        per_crate_max_loc.insert("cmuxd-net".into(), 8_000);
        per_crate_max_loc.insert("cmuxd-cli".into(), 5_000);
        per_crate_max_loc.insert("cmuxd".into(), 8_000);
        per_crate_max_loc.insert("cmuxd-lint".into(), 3_000);
        Self {
            max_total_loc: 35_000,
            max_crate_loc: 8_000,
            per_crate_max_loc,
            max_file_lines: 600,
            max_async_fn_lines: 150,
            max_serde_tagged_variants: 32,
            forbid_prod_unwrap_expect: true,
            check_lockfile_duplicates: true,
        }
    }
}

/// Summary report produced by scanning the `cmuxd` workspace.
#[derive(Debug, Default)]
pub struct AuditReport {
    pub total_loc: usize,
    pub crate_loc: BTreeMap<String, usize>,
    pub max_file_seen: Option<(String, usize)>,
    pub max_async_fn_seen: Option<(String, usize)>,
    pub max_serde_enum_seen: Option<(String, usize)>,
    pub violations: Vec<String>,
}

/// Strip comments and string literals on a line-preserving basis.
pub use scan::strip_comments_and_strings;

/// Run all architectural budget checks rooted at `workspace_root` (the `cmuxd/` directory).
pub fn audit_workspace(workspace_root: &Path, cfg: &BudgetConfig) -> AuditReport {
    let mut report = AuditReport::default();
    let crates_dir = workspace_root.join("crates");
    let Ok(entries) = fs::read_dir(&crates_dir) else {
        report.violations.push(format!(
            "missing crates directory at {}",
            crates_dir.display()
        ));
        return report;
    };

    let mut crate_dirs: Vec<PathBuf> = entries
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.is_dir() && p.join("Cargo.toml").is_file())
        .collect();
    crate_dirs.sort();

    for crate_dir in crate_dirs {
        let Some(crate_name) = crate_dir.file_name().and_then(|s| s.to_str()) else {
            continue;
        };
        manifest::audit_crate_manifest(crate_name, &crate_dir.join("Cargo.toml"), &mut report);
        audit_crate_sources(crate_name, &crate_dir.join("src"), cfg, &mut report);
    }

    report.total_loc = report.crate_loc.values().sum();
    if report.total_loc > cfg.max_total_loc {
        report.violations.push(format!(
            "workspace total production non-blank LOC {} exceeds hard limit {}",
            report.total_loc, cfg.max_total_loc
        ));
    }

    if cfg.check_lockfile_duplicates {
        let lock_path = workspace_root.join("Cargo.lock");
        if lock_path.is_file() {
            lockfile::audit_lockfile(&lock_path, &mut report);
        }
    }

    report
}

fn audit_crate_sources(
    crate_name: &str,
    src_dir: &Path,
    cfg: &BudgetConfig,
    report: &mut AuditReport,
) {
    if !src_dir.is_dir() {
        return;
    }
    let mut rs_files = Vec::new();
    collect_rs_files(src_dir, &mut rs_files);
    rs_files.sort();

    let mut total_non_blank_loc = 0usize;
    for path in rs_files {
        let fname = path.file_name().and_then(|s| s.to_str()).unwrap_or("");
        if fname.ends_with("_tests.rs") || fname.ends_with("_test.rs") {
            report.violations.push(format!(
                "{crate_name}: inline test file inside src/: {}",
                path.display()
            ));
        }
        let Ok(content) = fs::read_to_string(&path) else {
            report
                .violations
                .push(format!("cannot read {}", path.display()));
            continue;
        };

        let line_count = content.lines().count();
        let label = path.display().to_string();
        if report
            .max_file_seen
            .as_ref()
            .map(|(_, max)| line_count > *max)
            .unwrap_or(true)
        {
            report.max_file_seen = Some((label.clone(), line_count));
        }
        if line_count > cfg.max_file_lines {
            report.violations.push(format!(
                "{crate_name}: file {label} has {line_count} lines (max {})",
                cfg.max_file_lines
            ));
        }

        total_non_blank_loc += content.lines().filter(|l| !l.trim().is_empty()).count();

        scan::check_cfg_test_in_src(crate_name, &path, &content, report);
        if cfg.forbid_prod_unwrap_expect {
            scan::check_unwrap_expect(crate_name, &path, &content, report);
        }
        scan::check_async_fn_lengths(crate_name, &path, &content, cfg, report);
        scan::check_serde_tagged_enums(crate_name, &path, &content, cfg, report);
        scan::check_cross_platform_isolation(crate_name, &path, &content, report);
    }

    report
        .crate_loc
        .insert(crate_name.to_string(), total_non_blank_loc);

    let limit = cfg
        .per_crate_max_loc
        .get(crate_name)
        .copied()
        .unwrap_or(cfg.max_crate_loc)
        .min(cfg.max_crate_loc);
    if total_non_blank_loc > limit {
        report.violations.push(format!(
            "{crate_name}: production non-blank LOC {total_non_blank_loc} exceeds limit {limit}"
        ));
    }
}

fn collect_rs_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_rs_files(&path, out);
        } else if path.extension().and_then(|s| s.to_str()) == Some("rs") {
            out.push(path);
        }
    }
}
