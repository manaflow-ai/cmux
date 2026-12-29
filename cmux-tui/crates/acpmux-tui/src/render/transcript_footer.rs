//! Persistent transcript footer rows (`working_row` and `capacity_row`).

use super::*;

/// The footer while acpmux waits out a capacity cut: the GUI's calm line, counting down.
pub(super) fn capacity_row(wait: &serde_json::Value, c: &Chrome) -> Row {
    let label = crate::capacity_wait::line(wait, now_ms());
    let line = Line::from(vec![
        Span::styled("◷ ".to_owned(), Style::default().fg(c.attention_fg)),
        Span::styled(label.clone(), c.muted()),
    ]);
    Row { line, text: format!("◷ {label}"), item: usize::MAX, toggle: None }
}

pub(super) fn working_row(t: &Transcript, c: &Chrome) -> Row {
    // Codex-style persistent footer: it remains visible while a tool or
    // thought streams, and carries the normalized activity plus the
    // interrupt affordance so the user never has to infer whether work
    // is still live from the last transcript row.
    use std::fmt::Write as _;
    let now = now_ms();
    let elapsed = match t.turn_times.last() {
        Some((_, start, None)) => duration_label(now.saturating_sub(*start)),
        _ => "…".to_owned(),
    };
    // A /compact reads as one from its first frame (cmux#55784).
    let verb = if crate::live_line::compacting(t) { "Compacting conversation" } else { "Working" };
    let mut label = format!("{verb} ({elapsed} · Esc to interrupt)");
    // Silent and idle, it names what it waits on (cmux#50146).
    if let Some(wait) = crate::live_line::waiting(t, now) {
        label.push_str(" · ");
        label.push_str(&wait);
    }
    if let Some(activity) = t.activity.as_deref().filter(|s| !s.is_empty()) {
        label.push_str(" · ");
        label.push_str(activity);
    }
    if t.active_terminals > 0 {
        let _ = write!(
            label,
            " · {} background terminal{}",
            t.active_terminals,
            if t.active_terminals == 1 { "" } else { "s" }
        );
    } else if t.active_tools > 0 {
        let _ = write!(
            label,
            " · {} active tool{}",
            t.active_tools,
            if t.active_tools == 1 { "" } else { "s" }
        );
    }
    if let Some(wait) = t.subagent_wait(now) {
        label.push_str(" · ");
        label.push_str(&wait);
    }
    let queued = t.queue.len();
    if queued > 0 {
        let _ = write!(label, " · {queued} queued");
    }
    let mut spans = vec![Span::raw("")];
    spans.extend(super::super::shimmer::spans(&label, c.shimmer_base, c.shimmer_bright));
    let note = t.note.as_deref().map(|n| format!("  {n}")).unwrap_or_default();
    if !note.is_empty() {
        spans.push(Span::styled(note.clone(), c.dim()));
    }
    Row { line: Line::from(spans), text: format!("{label}{note}"), item: usize::MAX, toggle: None }
}
