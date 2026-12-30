//! A message as its lines of words (`crate::lines`).

use crate::parse::LinePreviewer;
use crate::{Words, folded};

/// Each line's preview; consecutive `|` lines as one block (a pipe table, or
/// rows the preview keeps as words); a fenced block's lines as written.
pub(crate) fn lines(markdown: &str, words: &Words) -> Vec<String> {
    let mut out = Vec::new();
    let mut table = String::new();
    let mut fence: Option<char> = None;
    let mut previewer = LinePreviewer::default();
    for raw in markdown.lines() {
        let line = raw.trim_start();
        let marker = if line.starts_with("```") {
            Some('`')
        } else if line.starts_with("~~~") {
            Some('~')
        } else {
            None
        };
        if let Some(c) = marker {
            if !table.is_empty() {
                push(&mut out, previewer.preview_block(&table, words));
                table.clear();
            }
            fence = match fence {
                None => Some(c),
                Some(open) if open == c => None,
                open => open,
            };
            continue;
        }
        if fence.is_some() {
            if !line.is_empty() {
                push(&mut out, folded(raw));
            }
            continue;
        }
        if line.starts_with('|') {
            if !table.is_empty() {
                table.push('\n');
            }
            table.push_str(line);
            continue;
        }
        if !table.is_empty() {
            push(&mut out, previewer.preview_block(&table, words));
            table.clear();
        }
        if !line.is_empty() {
            push(&mut out, previewer.preview_single_line(raw, words));
        }
    }
    if !table.is_empty() {
        push(&mut out, previewer.preview_block(&table, words));
    }
    out
}

/// Adds `line` to `out` unless it is empty.
fn push(out: &mut Vec<String>, line: String) {
    if !line.is_empty() {
        out.push(line);
    }
}
