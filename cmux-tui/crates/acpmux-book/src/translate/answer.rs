//! The turn's answer: the reply row its footer and Copy read, on the turn's group row as `answer`
//! (RFD 0226 section 6, step 1). The page worked it out from the whole turn on each shaping
//! (turns.ts `answerAt`); a page that reads rows now draws the row named here.
//!
//! The rule is the page's, row by row: walking back from the turn's end, the first reply that has
//! something to read and either reads as a takeaway (`fold::Reply::takeaway`, the page's
//! `isTakeaway`) or has no work after it. Work is a call that is neither an edit (`kind` edit or
//! fileChange) nor a render that rendered (renderCall.ts). Held as three ids, so it costs the same
//! on the thousandth turn as on the first.
use super::fold::Run;
use serde::{Deserialize, Serialize};

/// Render calls held open at once over a reply; past it the reply waits for none of them.
const MAX_RENDERS: usize = 16;

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Answer {
    /// The latest reply row with something to read and no work after it.
    since_work: Option<u64>,
    /// The latest reply row that reads as a takeaway.
    takeaway: Option<u64>,
    /// A reply whose only work after it is render calls still running: the answer again once each
    /// has rendered.
    held: Option<u64>,
    /// Those calls by key, and whether each has HTML to show.
    renders: Vec<(String, bool)>,
}

impl Answer {
    /// A reply row's first character with a glyph: it has something to read.
    pub fn reply(&mut self, id: u64) {
        self.since_work = Some(id);
        self.held = None;
        self.renders.clear();
    }
    /// A reply row closed: whether its own text reads as a takeaway.
    pub fn settle(&mut self, id: u64, seen: bool, takeaway: bool) {
        if seen && takeaway && self.takeaway.is_none_or(|was| was <= id) {
            self.takeaway = Some(id);
        }
    }
    /// A new call. An edit is not work; a render call is work until it renders.
    pub fn call(&mut self, key: &str, edit: bool, render: Option<bool>) {
        if edit {
            return;
        }
        match render {
            Some(html) if self.renders.len() < MAX_RENDERS => {
                if let Some(id) = self.since_work.take() {
                    self.held = Some(id);
                }
                if self.held.is_some() {
                    self.renders.push((key.into(), html));
                }
            }
            _ => {
                self.since_work = None;
                self.held = None;
                self.renders.clear();
            }
        }
    }
    /// Whether `key` is a render call the answer waits on.
    pub fn holds(&self, key: &str) -> bool {
        self.renders.iter().any(|call| call.0 == key)
    }
    /// A held render call's input came: whether it has HTML to show.
    pub fn render_input(&mut self, key: &str, html: bool) {
        if let Some(call) = self.renders.iter_mut().find(|call| call.0 == key) {
            call.1 |= html;
        }
    }
    /// A held render call ended: rendered, or not (failed, refused, no HTML) and so work.
    pub fn render_ended(&mut self, key: &str, rendered: bool) {
        let Some(at) = self.renders.iter().position(|call| call.0 == key) else { return };
        let (_, html) = self.renders.remove(at);
        if !(rendered && html) {
            self.held = None;
            self.renders.clear();
        } else if self.renders.is_empty() {
            self.since_work = self.held.take();
        }
    }
    /// Rows the harness took back.
    pub fn forget(&mut self, runs: &[Run]) {
        let gone =
            |id: &Option<u64>| id.is_some_and(|id| runs.iter().any(|r| r.0 <= id && id <= r.1));
        for id in [&mut self.since_work, &mut self.takeaway, &mut self.held] {
            if gone(id) {
                *id = None;
            }
        }
    }
    /// The answer as the group row carries it: a row id, or `null` for a turn with none.
    pub fn field(&self) -> String {
        self.since_work.or(self.takeaway).map_or_else(|| "null".into(), |id| id.to_string())
    }
}

/// A character the page draws: neither whitespace nor zero-width (visibleMessage.ts).
pub(super) fn visible(ch: char) -> bool {
    !ch.is_whitespace()
        && !matches!(ch, '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{FEFF}' | '\u{2060}')
}

/// A render call by its title or tool name: `render` or `html_render` at its end after a
/// separator, a trailing `(server)` note allowed (renderCall.ts `NAME`).
pub(super) fn render_name(name: &str) -> bool {
    let mut name = name.trim();
    if let Some(rest) = name.strip_suffix(')')
        && let Some((head, note)) = rest.rsplit_once('(')
        && !note.contains(')')
    {
        name = head.trim_end();
    }
    let lower = name.to_ascii_lowercase();
    let Some(before) = lower.strip_suffix("render") else { return false };
    before.is_empty()
        || before.ends_with(|ch: char| matches!(ch, '_' | '.' | '/' | ':') || ch.is_whitespace())
}

/// Whether a call's input names HTML with a glyph in it (renderCall.ts: `input.html` not blank).
pub(super) fn has_html(input: &serde_json::value::RawValue) -> bool {
    #[derive(Deserialize)]
    struct Input<'a> {
        #[serde(borrow, default)]
        html: Option<std::borrow::Cow<'a, str>>,
    }
    serde_json::from_str::<Input<'_>>(input.get())
        .ok()
        .and_then(|input| input.html)
        .is_some_and(|html| !html.trim().is_empty())
}

#[cfg(test)]
#[path = "answer_tests.rs"]
mod tests;
