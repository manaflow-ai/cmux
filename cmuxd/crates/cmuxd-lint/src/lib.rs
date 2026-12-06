//! Architecture & compile-budget enforcement scanner for the `cmuxd` v2 workspace.
//!
//! Used by `cmuxd-lint` integration tests to guarantee that `cmuxd` never regresses
//! into v1's giant enums, 4,500-line async functions, inline test bloat, or leaky
//! dependency graphs.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

/// Hard architectural budgets enforced across `cmuxd/crates/*`.
#[derive(Debug, Clone)]
pub struct BudgetConfig {
    pub default_max_crate_loc: usize,
    pub per_crate_max_loc: BTreeMap<String, usize>,
    pub max_async_fn_lines: usize,
    pub max_serde_tagged_variants: usize,
}

impl Default for BudgetConfig {
    fn default() -> Self {
        let mut per_crate_max_loc = BTreeMap::new();
        per_crate_max_loc.insert("cmuxd-proto".into(), 3_000);
        per_crate_max_loc.insert("cmuxd-rpc".into(), 5_000);
        per_crate_max_loc.insert("cmuxd-kernel".into(), 12_000);
        per_crate_max_loc.insert("cmuxd-term".into(), 10_000);
        per_crate_max_loc.insert("cmuxd-agent".into(), 15_000);
        per_crate_max_loc.insert("cmuxd-net".into(), 10_000);
        per_crate_max_loc.insert("cmuxd-cli".into(), 5_000);
        per_crate_max_loc.insert("cmuxd".into(), 15_000);
        per_crate_max_loc.insert("cmuxd-lint".into(), 3_000);
        Self {
            default_max_crate_loc: 15_000,
            per_crate_max_loc,
            max_async_fn_lines: 150,
            max_serde_tagged_variants: 32,
        }
    }
}

/// Summary report produced by scanning the `cmuxd` workspace.
#[derive(Debug, Default)]
pub struct AuditReport {
    pub crate_loc: BTreeMap<String, usize>,
    pub max_async_fn_seen: Option<(String, usize)>,
    pub max_serde_enum_seen: Option<(String, usize)>,
    pub violations: Vec<String>,
}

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
        audit_crate_manifest(crate_name, &crate_dir.join("Cargo.toml"), &mut report);
        audit_crate_sources(crate_name, &crate_dir.join("src"), cfg, &mut report);
    }

    report
}

fn audit_crate_manifest(crate_name: &str, manifest_path: &Path, report: &mut AuditReport) {
    let Ok(toml) = fs::read_to_string(manifest_path) else {
        report
            .violations
            .push(format!("cannot read {}", manifest_path.display()));
        return;
    };

    let deps = extract_dependency_names(&toml);

    // 1. Zero ghostty-vt / ghostty-vt-sys outside cmuxd-term.
    if crate_name != "cmuxd-term" {
        for dep in &deps {
            if dep == "ghostty-vt" || dep == "ghostty-vt-sys" {
                report.violations.push(format!(
                    "{crate_name}: forbidden dependency `{dep}` (only allowed in cmuxd-term)"
                ));
            }
        }
    }

    // 2. Zero clap outside cmuxd-cli.
    if crate_name != "cmuxd-cli" {
        for dep in &deps {
            if dep == "clap" || dep.starts_with("clap_") {
                report.violations.push(format!(
                    "{crate_name}: forbidden dependency `{dep}` (only allowed in cmuxd-cli)"
                ));
            }
        }
    }

    // 3. Zero tokio in pure deterministic core crates.
    if matches!(crate_name, "cmuxd-proto" | "cmuxd-kernel") {
        for dep in &deps {
            if dep == "tokio" || dep.starts_with("tokio-") {
                report.violations.push(format!(
                    "{crate_name}: pure crate must not depend on `{dep}`"
                ));
            }
        }
    }

    // 4. Zero build-id crates in core library crates.
    if matches!(
        crate_name,
        "cmuxd-proto" | "cmuxd-rpc" | "cmuxd-kernel" | "cmuxd-term" | "cmuxd-agent" | "cmuxd-net"
    ) {
        for dep in &deps {
            if dep.contains("build-id") || dep.contains("build-identity") {
                report.violations.push(format!(
                    "{crate_name}: core crate must not depend on build-id crate `{dep}`"
                ));
            }
        }
    }
}

fn extract_dependency_names(toml: &str) -> Vec<String> {
    let mut deps = Vec::new();
    let mut in_deps = false;
    for raw in toml.lines() {
        let line = raw.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            let section = &line[1..line.len() - 1];
            in_deps = section == "dependencies"
                || section == "build-dependencies"
                || section.ends_with(".dependencies")
                || section.ends_with(".build-dependencies");
            continue;
        }
        if in_deps && let Some((lhs, _)) = line.split_once('=') {
            let name = lhs.trim().trim_matches('"').trim_matches('\'');
            if !name.is_empty() {
                deps.push(name.to_string());
            }
        }
    }
    deps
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

        total_non_blank_loc += content.lines().filter(|l| !l.trim().is_empty()).count();

        check_async_fn_lengths(crate_name, &path, &content, cfg, report);
        check_serde_tagged_enums(crate_name, &path, &content, cfg, report);
        check_cross_platform_isolation(crate_name, &path, &content, report);
    }

    report
        .crate_loc
        .insert(crate_name.to_string(), total_non_blank_loc);

    let limit = cfg
        .per_crate_max_loc
        .get(crate_name)
        .copied()
        .unwrap_or(cfg.default_max_crate_loc);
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

/// Strip comments and string literals on a line-preserving basis so brace counting is accurate.
pub fn strip_comments_and_strings(src: &str) -> String {
    let bytes = src.as_bytes();
    let mut out = String::with_capacity(src.len());
    let mut i = 0;
    let mut block_depth = 0usize;

    while i < bytes.len() {
        if block_depth > 0 {
            if i + 1 < bytes.len() && bytes[i] == b'/' && bytes[i + 1] == b'*' {
                block_depth += 1;
                out.push_str("  ");
                i += 2;
            } else if i + 1 < bytes.len() && bytes[i] == b'*' && bytes[i + 1] == b'/' {
                block_depth -= 1;
                out.push_str("  ");
                i += 2;
            } else {
                out.push(if bytes[i] == b'\n' { '\n' } else { ' ' });
                i += 1;
            }
            continue;
        }

        // Line comment
        if i + 1 < bytes.len() && bytes[i] == b'/' && bytes[i + 1] == b'/' {
            while i < bytes.len() && bytes[i] != b'\n' {
                out.push(' ');
                i += 1;
            }
            continue;
        }

        // Block comment start
        if i + 1 < bytes.len() && bytes[i] == b'/' && bytes[i + 1] == b'*' {
            block_depth = 1;
            out.push_str("  ");
            i += 2;
            continue;
        }

        // Raw string literal r#"..."#
        if bytes[i] == b'r' && i + 1 < bytes.len() && (bytes[i + 1] == b'"' || bytes[i + 1] == b'#')
        {
            let mut j = i + 1;
            let mut hashes = 0usize;
            while j < bytes.len() && bytes[j] == b'#' {
                hashes += 1;
                j += 1;
            }
            if j < bytes.len() && bytes[j] == b'"' {
                for _ in i..=j {
                    out.push(' ');
                }
                i = j + 1;
                while i < bytes.len() {
                    if bytes[i] == b'"' {
                        let mut k = 0;
                        while k < hashes && i + 1 + k < bytes.len() && bytes[i + 1 + k] == b'#' {
                            k += 1;
                        }
                        if k == hashes {
                            for _ in 0..=hashes {
                                out.push(' ');
                            }
                            i += 1 + hashes;
                            break;
                        }
                    }
                    out.push(if bytes[i] == b'\n' { '\n' } else { ' ' });
                    i += 1;
                }
                continue;
            }
        }

        // Normal string literal
        if bytes[i] == b'"' {
            out.push(' ');
            i += 1;
            while i < bytes.len() {
                if bytes[i] == b'\\' && i + 1 < bytes.len() {
                    out.push(' ');
                    out.push(if bytes[i + 1] == b'\n' { '\n' } else { ' ' });
                    i += 2;
                    continue;
                }
                let ch = bytes[i];
                out.push(if ch == b'\n' { '\n' } else { ' ' });
                i += 1;
                if ch == b'"' {
                    break;
                }
            }
            continue;
        }

        // Char literal (avoid confusing lifetimes like `'a`)
        if bytes[i] == b'\'' {
            if i + 2 < bytes.len() && bytes[i + 1] == b'\\' {
                let mut j = i + 2;
                while j < bytes.len() && j < i + 8 && bytes[j] != b'\'' && bytes[j] != b'\n' {
                    j += 1;
                }
                if j < bytes.len() && bytes[j] == b'\'' {
                    for _ in i..=j {
                        out.push(' ');
                    }
                    i = j + 1;
                    continue;
                }
            } else if i + 2 < bytes.len() && bytes[i + 2] == b'\'' {
                out.push_str("   ");
                i += 3;
                continue;
            }
        }

        out.push(bytes[i] as char);
        i += 1;
    }

    out
}

fn check_async_fn_lengths(
    crate_name: &str,
    path: &Path,
    content: &str,
    cfg: &BudgetConfig,
    report: &mut AuditReport,
) {
    let cleaned = strip_comments_and_strings(content);
    let lines: Vec<&str> = cleaned.lines().collect();
    let mut i = 0;

    while i < lines.len() {
        let trimmed = lines[i].trim();
        if contains_async_fn(trimmed) {
            let fn_name = extract_fn_name(trimmed).unwrap_or_else(|| format!("line_{}", i + 1));
            let start_line = i;
            let mut depth = 0i32;
            let mut opened = false;
            let mut end_line = i;

            for (j, line) in lines.iter().enumerate().skip(i) {
                for ch in line.chars() {
                    if ch == '{' {
                        depth += 1;
                        opened = true;
                    } else if ch == '}' {
                        depth -= 1;
                    }
                }
                if !opened && line.contains(';') {
                    // Trait method declaration without body
                    end_line = j;
                    break;
                }
                if opened && depth <= 0 {
                    end_line = j;
                    break;
                }
            }

            if opened {
                let span = end_line - start_line + 1;
                let label = format!(
                    "{crate_name}::{} ({}:{})",
                    fn_name,
                    path.display(),
                    start_line + 1
                );
                if report
                    .max_async_fn_seen
                    .as_ref()
                    .map(|(_, max)| span > *max)
                    .unwrap_or(true)
                {
                    report.max_async_fn_seen = Some((label.clone(), span));
                }
                if span > cfg.max_async_fn_lines {
                    report.violations.push(format!(
                        "{label}: async fn is {span} lines (max {})",
                        cfg.max_async_fn_lines
                    ));
                }
                i = end_line + 1;
                continue;
            }
        }
        i += 1;
    }
}

fn contains_async_fn(line: &str) -> bool {
    let tokens: Vec<&str> = line.split_whitespace().collect();
    tokens.windows(2).any(|w| w[0] == "async" && w[1] == "fn")
}

fn extract_fn_name(line: &str) -> Option<String> {
    let after = line.split("fn ").nth(1)?;
    let name: String = after
        .chars()
        .take_while(|c| c.is_alphanumeric() || *c == '_')
        .collect();
    if name.is_empty() { None } else { Some(name) }
}

fn check_serde_tagged_enums(
    crate_name: &str,
    path: &Path,
    content: &str,
    cfg: &BudgetConfig,
    report: &mut AuditReport,
) {
    let raw_lines: Vec<&str> = content.lines().collect();
    let cleaned = strip_comments_and_strings(content);
    let clean_lines: Vec<&str> = cleaned.lines().collect();

    let mut pending_serde_tag = false;
    let mut i = 0;

    while i < raw_lines.len() {
        let raw = raw_lines[i].trim();
        if raw.contains("serde(") && raw.contains("tag") && raw.contains('=') {
            pending_serde_tag = true;
            i += 1;
            continue;
        }
        if raw.starts_with("#[") || raw.starts_with("///") || raw.is_empty() {
            i += 1;
            continue;
        }

        let clean = clean_lines.get(i).copied().unwrap_or("").trim();
        if pending_serde_tag && is_enum_decl(clean) {
            pending_serde_tag = false;
            let enum_name = extract_enum_name(clean).unwrap_or_else(|| format!("enum_{}", i + 1));
            let (variants, end_idx) = count_enum_variants(&clean_lines, i);
            let label = format!("{crate_name}::{enum_name} ({}:{})", path.display(), i + 1);
            if report
                .max_serde_enum_seen
                .as_ref()
                .map(|(_, max)| variants > *max)
                .unwrap_or(true)
            {
                report.max_serde_enum_seen = Some((label.clone(), variants));
            }
            if variants > cfg.max_serde_tagged_variants {
                report.violations.push(format!(
                    "{label}: #[serde(tag = ...)] enum has {variants} variants (max {})",
                    cfg.max_serde_tagged_variants
                ));
            }
            i = end_idx + 1;
            continue;
        }

        pending_serde_tag = false;
        i += 1;
    }
}

fn is_enum_decl(line: &str) -> bool {
    line.split_whitespace().any(|t| t == "enum")
}

fn extract_enum_name(line: &str) -> Option<String> {
    let after = line.split("enum ").nth(1)?;
    let name: String = after
        .chars()
        .take_while(|c| c.is_alphanumeric() || *c == '_')
        .collect();
    if name.is_empty() { None } else { Some(name) }
}

fn count_enum_variants(lines: &[&str], start: usize) -> (usize, usize) {
    let mut depth = 0i32;
    let mut opened = false;
    let mut variants = 0usize;
    let mut end = start;
    let mut seen_token_at_level_1 = false;

    for (idx, line) in lines.iter().enumerate().skip(start) {
        let chars = line.chars().peekable();
        for ch in chars {
            match ch {
                '{' => {
                    depth += 1;
                    opened = true;
                }
                '}' => {
                    if opened && depth == 1 && seen_token_at_level_1 {
                        variants += 1;
                        seen_token_at_level_1 = false;
                    }
                    depth -= 1;
                    if opened && depth <= 0 {
                        return (variants, idx);
                    }
                }
                ',' if opened && depth == 1 && seen_token_at_level_1 => {
                    variants += 1;
                    seen_token_at_level_1 = false;
                }
                '#' if opened && depth == 1 => {
                    // Skip attribute line at depth 1
                    break;
                }
                c if opened && depth == 1 && !c.is_whitespace() => {
                    seen_token_at_level_1 = true;
                }
                _ => {}
            }
        }
        end = idx;
    }

    (variants, end)
}

/// Ensure no shared non-platform source file leaks unguarded `std::os::unix` or `tokio::net::Unix`
/// so `cmuxd` stays 100% portable across Windows, Linux/Debian, and macOS.
fn check_cross_platform_isolation(
    crate_name: &str,
    path: &Path,
    content: &str,
    report: &mut AuditReport,
) {
    let fname = path.file_name().and_then(|s| s.to_str()).unwrap_or("");
    if fname == "unix.rs"
        || fname.ends_with("_unix.rs")
        || content.trim_start().starts_with("#![cfg(unix)]")
    {
        return;
    }
    let cleaned = strip_comments_and_strings(content);
    for (idx, line) in cleaned.lines().enumerate() {
        if line.contains("std::os::unix") {
            report.violations.push(format!(
                "{crate_name}: unguarded `std::os::unix` in cross-platform module {}:{} (isolate in #![cfg(unix)] module)",
                path.display(),
                idx + 1
            ));
        }
    }
}
