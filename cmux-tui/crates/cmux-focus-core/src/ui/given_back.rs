//! Keys the daemon gave back from a terminal creation that did not take them
//! (Swift `GivenBackInput`, `terminal-input-unclaimed`). They are held until a
//! terminal of the window they were typed in can take them, never a terminal
//! of another window (Lawrence 2026-10-23: "i type in one window of cmux, but
//! the text appears in another window"). Keys of no known window are dropped.
//! Keys held longer than the limit are dropped, never typed.
//!
//! Keys of a creation the person closed are dropped too, whether already held
//! or given back later: the close moves the focus to a neighbour terminal,
//! which must not get them.

use serde::{Deserialize, Serialize};

/// How long given-back keys wait by default (3 s).
pub const DEFAULT_LIMIT_NS: i64 = 3_000_000_000;
/// How many closed creating terminals are remembered.
pub const CLOSED_LIMIT: usize = 32;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Piece {
    /// The creating terminal the piece came from (None: not named).
    terminal: Option<String>,
    bytes: Vec<u8>,
}

/// The app's holder of given-back keys. A value the app keeps and sends back.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct GivenBackInput {
    held: Vec<Piece>,
    /// The creating terminals the person closed, oldest first.
    closed: Vec<String>,
    /// The window the held keys were typed in.
    window: Option<String>,
    since_ns: Option<i64>,
    pub limit_ns: i64,
}

impl Default for GivenBackInput {
    fn default() -> Self {
        Self::new(DEFAULT_LIMIT_NS)
    }
}

impl GivenBackInput {
    pub fn new(limit_ns: i64) -> Self {
        Self { held: Vec::new(), closed: Vec::new(), window: None, since_ns: None, limit_ns }
    }

    /// Whether no keys are held.
    pub fn is_empty(&self) -> bool {
        self.held.is_empty()
    }

    /// Adds `more`, typed in `window` (from creating terminal `terminal`),
    /// then returns everything held for the window's focused terminal when
    /// there is one (`has_target`) and the held keys were typed in `window`.
    pub fn deliver(
        &mut self,
        more: &[u8],
        terminal: Option<&str>,
        window: Option<&str>,
        has_target: bool,
        now_ns: i64,
    ) -> Option<Vec<u8>> {
        if self.since_ns.is_some_and(|since| now_ns.saturating_sub(since) > self.limit_ns) {
            self.drop_held();
        }
        let closed = terminal.is_some_and(|terminal| self.closed.iter().any(|c| c == terminal));
        if let Some(window) = window.filter(|_| !more.is_empty() && !closed) {
            if self.window.as_deref() != Some(window) {
                self.drop_held();
            }
            // Fast path: nothing else held and a target is ready in this window.
            if self.held.is_empty() && has_target {
                self.drop_held();
                return Some(more.to_vec());
            }
            if self.held.is_empty() {
                self.since_ns = Some(now_ns);
            }
            if self.window.as_deref() != Some(window) {
                self.window = Some(window.to_owned());
            }
            self.held.push(Piece { terminal: terminal.map(str::to_owned), bytes: more.to_vec() });
        }
        let window = window?;
        if self.held.is_empty() || self.window.as_deref() != Some(window) || !has_target {
            return None;
        }
        let bytes = if self.held.len() == 1 {
            self.held.pop().map(|piece| piece.bytes).unwrap_or_default()
        } else {
            let total: usize = self.held.iter().map(|piece| piece.bytes.len()).sum();
            let mut out = Vec::with_capacity(total);
            for piece in &self.held {
                out.extend_from_slice(&piece.bytes);
            }
            out
        };
        self.drop_held();
        Some(bytes)
    }

    /// The person closed the pane of creating terminal `terminal` before it
    /// started: its held keys are dropped now, and later ones when they come.
    pub fn creation_closed(&mut self, terminal: &str) {
        self.held.retain(|piece| piece.terminal.as_deref() != Some(terminal));
        if self.held.is_empty() {
            self.drop_held();
        }
        self.closed.retain(|closed| closed != terminal);
        self.closed.push(terminal.to_owned());
        if self.closed.len() > CLOSED_LIMIT {
            let extra = self.closed.len().saturating_sub(CLOSED_LIMIT);
            self.closed.drain(..extra);
        }
    }

    fn drop_held(&mut self) {
        self.held.clear();
        self.window = None;
        self.since_ns = None;
    }
}

#[cfg(test)]
#[path = "given_back_tests.rs"]
mod tests;
