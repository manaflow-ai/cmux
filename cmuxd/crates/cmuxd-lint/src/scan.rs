use crate::{AuditReport, BudgetConfig};
use std::path::Path;

/// Strip comments and string literals on a line-preserving basis so token/brace scanning is accurate.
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

        if i + 1 < bytes.len() && bytes[i] == b'/' && bytes[i + 1] == b'/' {
            while i < bytes.len() && bytes[i] != b'\n' {
                out.push(' ');
                i += 1;
            }
            continue;
        }

        if i + 1 < bytes.len() && bytes[i] == b'/' && bytes[i + 1] == b'*' {
            block_depth = 1;
            out.push_str("  ");
            i += 2;
            continue;
        }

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

pub(crate) fn check_cfg_test_in_src(
    crate_name: &str,
    path: &Path,
    content: &str,
    report: &mut AuditReport,
) {
    let cleaned = strip_comments_and_strings(content);
    for (idx, line) in cleaned.lines().enumerate() {
        let compact: String = line.chars().filter(|c| !c.is_whitespace()).collect();
        if compact.contains("#[cfg(test)]") {
            report.violations.push(format!(
                "{crate_name}: inline `#[cfg(test)]` forbidden inside src/ at {}:{} (move tests to tests/)",
                path.display(),
                idx + 1
            ));
        }
    }
}

pub(crate) fn check_unwrap_expect(
    crate_name: &str,
    path: &Path,
    content: &str,
    report: &mut AuditReport,
) {
    let cleaned = strip_comments_and_strings(content);
    for (idx, line) in cleaned.lines().enumerate() {
        if line.contains(".unwrap()") || line.contains(".expect(") {
            report.violations.push(format!(
                "{crate_name}: production panic call (`unwrap`/`expect`) at {}:{}",
                path.display(),
                idx + 1
            ));
        }
    }
}

pub(crate) fn check_async_fn_lengths(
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

pub(crate) fn check_serde_tagged_enums(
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

pub(crate) fn check_cross_platform_isolation(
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
        for ch in line.chars() {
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
                '#' if opened && depth == 1 => break,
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
