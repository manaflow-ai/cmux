//! Diff and text formatting for transcript rows.

use serde_json::Value;

/// Line diff of two texts: `+`, `-` and ` ` prefixed lines, in order. LCS
/// on lines, bounded so a huge file falls back to "everything changed".
pub fn diff_lines(old: &str, new: &str) -> Vec<(char, String)> {
    let a: Vec<&str> = old.lines().collect();
    let b: Vec<&str> = new.lines().collect();
    if a.len() * b.len() > 400_000 {
        let mut out: Vec<(char, String)> = a.iter().map(|l| ('-', l.to_string())).collect();
        out.extend(b.iter().map(|l| ('+', l.to_string())));
        return out;
    }
    let (n, m) = (a.len(), b.len());
    // Cell `i * width + j`: the longest common subsequence of `a[i..]` and `b[j..]`.
    let width = m + 1;
    let mut lcs = vec![0u32; (n + 1) * width];
    let at = |lcs: &[u32], i: usize, j: usize| lcs.get(i * width + j).copied().unwrap_or(0);
    for (i, x) in a.iter().enumerate().rev() {
        for (j, y) in b.iter().enumerate().rev() {
            let v = if x == y {
                at(&lcs, i + 1, j + 1) + 1
            } else {
                at(&lcs, i + 1, j).max(at(&lcs, i, j + 1))
            };
            if let Some(cell) = lcs.get_mut(i * width + j) {
                *cell = v;
            }
        }
    }
    let (mut i, mut j) = (0, 0);
    let mut out = Vec::new();
    while let (Some(x), Some(y)) = (a.get(i), b.get(j)) {
        if x == y {
            out.push((' ', x.to_string()));
            i += 1;
            j += 1;
        } else if at(&lcs, i + 1, j) >= at(&lcs, i, j + 1) {
            out.push(('-', x.to_string()));
            i += 1;
        } else {
            out.push(('+', y.to_string()));
            j += 1;
        }
    }
    out.extend(a.get(i..).unwrap_or_default().iter().map(|l| ('-', l.to_string())));
    out.extend(b.get(j..).unwrap_or_default().iter().map(|l| ('+', l.to_string())));
    out
}

/// A diff block as transcript detail: the path, then changed lines with two
/// lines of context, hunks separated by `…`.
pub fn diff_text(path: &str, old: &str, new: &str) -> String {
    let lines = diff_lines(old, new);
    let keep: Vec<bool> = (0..lines.len())
        .map(|i| {
            let lo = i.saturating_sub(2);
            let hi = (i + 3).min(lines.len());
            lines.get(lo..hi).unwrap_or_default().iter().any(|(k, _)| *k != ' ')
        })
        .collect();
    let mut out = String::new();
    if !path.is_empty() {
        out.push_str(&format!("@@ {path}\n"));
    }
    let mut gap = false;
    for ((k, l), &kept) in lines.iter().zip(&keep) {
        if !kept {
            gap = true;
            continue;
        }
        if gap && !out.is_empty() && !out.ends_with("@@ ") {
            out.push_str("…\n");
            gap = false;
        }
        out.push(*k);
        out.push(' ');
        out.push_str(l);
        out.push('\n');
    }
    out.trim_end().to_owned()
}

/// (+lines, -lines) when `detail` is a diff, else None.
pub fn diff_counts(detail: &str) -> Option<(usize, usize)> {
    if !detail.starts_with("@@ ")
        && !detail.lines().any(|l| l.starts_with("+ ") || l.starts_with("- "))
    {
        return None;
    }
    let plus = detail.lines().filter(|l| l.starts_with("+ ")).count();
    let minus = detail.lines().filter(|l| l.starts_with("- ")).count();
    if plus + minus == 0 { None } else { Some((plus, minus)) }
}

pub(super) fn text_of(content: &Value) -> String {
    match content {
        Value::Array(items) => items.iter().map(text_of).collect::<Vec<_>>().join(""),
        Value::Object(o) => {
            if let Some(t) = o.get("text").and_then(Value::as_str) {
                t.to_owned()
            } else if let Some(c) = o.get("content") {
                text_of(c)
            } else if o.get("type").and_then(Value::as_str) == Some("image") {
                "[image]".into()
            } else if let Some(r) = o.get("resource") {
                r.get("text").and_then(Value::as_str).unwrap_or("[resource]").to_owned()
            } else {
                String::new()
            }
        }
        Value::String(s) => s.clone(),
        _ => String::new(),
    }
}

/// Whether a user row's `shown` text is prompt `text`: the TUI's echo of a prompt with
/// images adds an `[image: …]` line (`tui/mod.rs`).
pub(super) fn shows_prompt(shown: &str, text: &str) -> bool {
    match shown.strip_prefix(text) {
        Some("") => true,
        Some(rest) => rest.starts_with(if text.is_empty() { "[image: " } else { "\n[image: " }),
        None => false,
    }
}
