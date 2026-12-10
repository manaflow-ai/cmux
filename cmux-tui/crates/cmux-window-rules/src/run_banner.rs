//! The words of the banners a finished sandboxed Run and a finished Cloud hand-off post, moved
//! from the app's `SandboxRunNotices.text` and `HandoffNotices.text`/`summary` (step A of the
//! Swift-to-Rust move; the Swift stays until the app-ffi re-pin, then goes). Pure text: the
//! localized state labels come from the caller, who owns the strings.
//!
//! Lengths count user-perceived characters (grapheme clusters), as Swift's `count` and `prefix`.

use serde::{Deserialize, Serialize};
use unicode_segmentation::UnicodeSegmentation;

/// A title's length limit; a longer one is cut to one less and ends in an ellipsis.
pub const MAX_TITLE_CHARACTERS: usize = 120;
/// How much of a hand-off's summary follows its state in the body.
pub const MAX_DETAIL_CHARACTERS: usize = 240;

/// How a Run or hand-off ended (the follower's `SandboxRunEnd.Outcome`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Outcome {
    Succeeded,
    Failed,
    TimedOut,
    Cancelled,
    NeedsYou,
}

/// A banner's title and body.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Text {
    pub title: String,
    pub body: String,
}

/// The localized body of a Run's banner, one per way it ended.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RunLabels {
    pub succeeded: String,
    pub failed: String,
    pub timed_out: String,
    pub cancelled: String,
}

/// The localized words of a hand-off's banner.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct HandoffLabels {
    /// The title when neither the chat nor the summary names the task.
    pub untitled: String,
    pub needs_you: String,
    pub done: String,
    pub failed: String,
}

/// Swift's `Character.isNewline`.
fn is_newline(c: char) -> bool {
    matches!(c, '\n' | '\r' | '\u{0B}' | '\u{0C}' | '\u{85}' | '\u{2028}' | '\u{2029}')
}

/// The first line of `text` that is not blank, trimmed.
pub fn first_line(text: &str) -> Option<String> {
    text.split(is_newline).map(str::trim).find(|line| !line.is_empty()).map(str::to_string)
}

/// `line` cut to a title: 120 characters at most, the last an ellipsis when cut.
pub fn clip_title(line: &str) -> String {
    if line.graphemes(true).count() > MAX_TITLE_CHARACTERS {
        let mut title: String = line.graphemes(true).take(MAX_TITLE_CHARACTERS - 1).collect();
        title.push('…');
        title
    } else {
        line.to_string()
    }
}

/// A sandboxed Run's banner: the task's first line, then how the Run ended. A Run never
/// stops for the person, so `NeedsYou` reads as a failure.
pub fn run_text(task: &str, outcome: Outcome, labels: &RunLabels) -> Text {
    let title = clip_title(&first_line(task).unwrap_or_default());
    let body = match outcome {
        Outcome::Succeeded => &labels.succeeded,
        Outcome::Failed | Outcome::NeedsYou => &labels.failed,
        Outcome::TimedOut => &labels.timed_out,
        Outcome::Cancelled => &labels.cancelled,
    };
    Text { title, body: body.clone() }
}

/// The hand-off's summary in a wait's `{"handoff": {...}}` (None: none, or not JSON).
pub fn handoff_summary(snapshot: &str) -> Option<String> {
    let value: serde_json::Value = serde_json::from_str(snapshot).ok()?;
    value.get("handoff")?.get("summary")?.as_str().map(str::to_string)
}

/// A hand-off's banner: the chat's title (else the summary's first line), then what happened
/// and, once it finished, the summary. `summary` is the wait's summary, `task` the record's.
pub fn handoff_text(
    summary: Option<&str>,
    task: &str,
    outcome: Outcome,
    chat: Option<&str>,
    labels: &HandoffLabels,
) -> Text {
    let summary = summary.unwrap_or(task);
    let first = first_line(summary);
    let named = chat
        .map(str::trim)
        .filter(|chat| !chat.is_empty())
        .map(str::to_string)
        .or_else(|| first.clone());
    let line = named.clone().unwrap_or_else(|| labels.untitled.clone());
    let title = clip_title(&line);
    let state = match outcome {
        Outcome::NeedsYou => &labels.needs_you,
        Outcome::Succeeded => &labels.done,
        Outcome::Failed | Outcome::TimedOut | Outcome::Cancelled => &labels.failed,
    };
    let detail = summary.trim();
    let body = if outcome == Outcome::NeedsYou || detail.is_empty() || named == first {
        state.clone()
    } else {
        let cut: String = detail.graphemes(true).take(MAX_DETAIL_CHARACTERS).collect();
        format!("{state}\n{cut}")
    };
    Text { title, body }
}

#[cfg(test)]
#[path = "run_banner_tests.rs"]
mod tests;
