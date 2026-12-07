//! Part of `Hub`; see `hub/mod.rs`. Every turn the log opens ends in exactly one terminal
//! `turn_result`: completed, failed, cancelled, or `superseded` with a reason.
//!
//! A turn opens with its `user_message` (a direct prompt, before its agent is up) or its
//! `turn_started`. Most paths end it themselves (`turns/finish.rs`, `shutdown.rs`,
//! `hosts.rs` recovery). Some replaced it with no end at all, and the turn read as running
//! forever: a queued inbox notice a newer notice took over before it started, a turn a host
//! adoption recovered and the next prompt's `turn_started` then replaced (2026-12-02: turn
//! `01a23273-…` stayed open behind `01a23279-…` after two adoptions), a prompt cut before its
//! start whose next prompt ran instead.
//!
//! Rather than find every such path, the append path closes the class in one place: the chat's
//! open turn is tracked as records are stored ([`OpenTurns`]), and a record that opens another
//! turn while one is open first writes the open one's `turn_result` with `status: superseded`,
//! its `reason` and `supersededBy` ([`Hub::end_replaced_turn`]). The tracker is seeded from the
//! log's end the first time a turn opens in this daemon, so a turn a previous daemon left open
//! (a process exit) is ended the same way when the next one starts. Old logs that already hold
//! such an orphan read it as ended where they list turns (`history_fold.rs` `end_orphan`).

use super::{Hub, Session};
use serde_json::{Value, json};
use std::collections::HashSet;

/// The record kind every turn ends with.
pub(super) const RESULT: &str = "turn_result";
/// The `status` of a turn a newer one replaced before it ended.
pub(crate) const SUPERSEDED: &str = "superseded";

/// The `reason` of a superseded turn.
pub(crate) mod reason {
    /// It was open across a host adoption (a daemon restart), and the next turn replaced it.
    pub const AFTER_ADOPTION: &str = "replaced_after_host_adoption";
    /// Accepted but never started (no `turn_started`): a newer prompt ran instead.
    pub const BEFORE_START: &str = "replaced_before_start";
    /// Started, and a newer turn started with no end logged for it.
    pub const BY_NEWER_TURN: &str = "replaced_by_newer_turn";
    /// Read from a log that holds no end for it (`history_fold.rs`, `rows/fold.rs`).
    pub const NO_TERMINAL_EVENT: &str = "no_terminal_event";
}

/// The kinds that open, end or re-home a turn, as the tracker reads them.
const KINDS: &[&str] = &[
    "user_message",
    "turn_started",
    "turn_result",
    "queued",
    "queue_removed",
    "prompt_refused",
    "host_adopted",
    "host_started",
];

/// The chat's open turn as its log says.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Open {
    pub turn_id: String,
    pub prompt_id: Option<String>,
    /// Seq of its `turn_started`, 0 while it has none.
    pub turn_seq: u64,
    /// A host was adopted (or started) while it was open.
    pub adopted: bool,
}

/// [`Open`] once this daemon knows it (`seeded`).
#[derive(Debug, Default)]
pub(super) struct OpenTurns {
    seeded: bool,
    open: Option<Open>,
}

fn text<'a>(msg: &'a Value, key: &str) -> Option<&'a str> {
    msg.get(key).and_then(Value::as_str).filter(|v| !v.is_empty())
}

/// The turn id record `kind`/`msg` opens, if it opens one. A steer goes into the running turn.
pub(super) fn opens<'a>(kind: &str, msg: &'a Value) -> Option<&'a str> {
    match kind {
        "turn_started" => text(msg, "turnId"),
        "user_message" if msg.get("steer") != Some(&Value::Bool(true)) => text(msg, "turnId"),
        _ => None,
    }
}

impl OpenTurns {
    /// The open turn, for tests and the seed.
    #[cfg(test)]
    pub(super) fn open(&self) -> Option<&Open> {
        self.open.as_ref()
    }

    /// Whether the tracker must read the log before it can judge `kind`/`msg`.
    fn needs_seed(&self, kind: &str, msg: &Value) -> bool {
        !self.seeded && opens(kind, msg).is_some()
    }

    /// The `turn_result` to write before `kind`/`msg`: the open turn's, when this record opens
    /// another. None when it opens none, the same turn, or nothing is open.
    pub(super) fn ends_before(&self, kind: &str, msg: &Value) -> Option<Value> {
        let next = opens(kind, msg)?;
        let open = self.open.as_ref().filter(|o| o.turn_id != next)?;
        let why = if open.adopted {
            reason::AFTER_ADOPTION
        } else if open.turn_seq == 0 {
            reason::BEFORE_START
        } else {
            reason::BY_NEWER_TURN
        };
        let next_prompt = text(msg, "promptId");
        let mut result = json!({
            "status": SUPERSEDED,
            "stopReason": "cancelled",
            "reason": why,
            "supersededBy": next,
            "turnId": open.turn_id,
            "promptId": open.prompt_id,
            "turnSeq": open.turn_seq,
            "agentStarted": open.turn_seq != 0,
        });
        // The same prompt run again under a new turn (a resend of a prompt cut before its start):
        // its records are that run's from here (`prompt_ledger.rs` `logged_prompt_state`).
        if next_prompt.is_some()
            && next_prompt == open.prompt_id.as_deref()
            && let Some(fields) = result.as_object_mut()
        {
            fields.insert(super::open_delivery::RERUN_ON_RESEND.to_owned(), Value::Bool(true));
        }
        Some(result)
    }

    /// Notes stored record `kind`/`msg` at `seq`.
    pub(super) fn step(&mut self, kind: &str, msg: &Value, seq: u64) {
        if let Some(turn) = opens(kind, msg) {
            let same = self.open.as_ref().filter(|o| o.turn_id == turn);
            let started = kind == "turn_started";
            let open = Open {
                turn_id: turn.to_owned(),
                prompt_id: text(msg, "promptId")
                    .map(str::to_owned)
                    .or_else(|| same.and_then(|o| o.prompt_id.clone())),
                turn_seq: if started { seq } else { same.map_or(0, |o| o.turn_seq) },
                adopted: same.is_some_and(|o| o.adopted),
            };
            self.open = Some(open);
            self.seeded = true;
            return;
        }
        match kind {
            // Any end ends the open turn when it names it or names none; a late end of another
            // turn leaves the open one open.
            RESULT => {
                let named = text(msg, "turnId");
                if named.is_none()
                    || self.open.as_ref().is_some_and(|o| Some(o.turn_id.as_str()) == named)
                {
                    self.open = None;
                }
                // As the seed reads it: the newest end says nothing older is open.
                self.seeded = true;
            }
            // Back to the queue, refused or removed before it started: the queue settles it.
            "queued" | "queue_removed" | "prompt_refused"
                if self
                    .open
                    .as_ref()
                    .is_some_and(|o| Some(o.turn_id.as_str()) == text(msg, "turnId")) =>
            {
                self.open = None;
            }
            "host_adopted" | "host_started" => {
                if let Some(o) = self.open.as_mut() {
                    o.adopted = true;
                }
            }
            _ => {}
        }
    }

    /// Seeds the tracker from the log's turn records, newest first (`back`): the newest record
    /// that opens or ends a turn says whether one is open.
    pub(super) fn seed(&mut self, back: impl IntoIterator<Item = (String, Value, u64)>) {
        let mut settled = HashSet::new();
        let mut adopted = false;
        let mut open = None::<Open>;
        for (kind, msg, seq) in back {
            if let Some(o) = open.as_mut() {
                // Its `turn_started` behind the `user_message` a watched turn logs after it.
                if kind == "turn_started" && text(&msg, "turnId") == Some(o.turn_id.as_str()) {
                    o.turn_seq = seq;
                    continue;
                }
                break;
            }
            match kind.as_str() {
                RESULT => break,
                "queued" | "queue_removed" | "prompt_refused" => {
                    if let Some(t) = text(&msg, "turnId") {
                        settled.insert(t.to_owned());
                    }
                }
                "host_adopted" | "host_started" => adopted = true,
                _ => {
                    let Some(turn) = opens(&kind, &msg) else { continue };
                    if settled.contains(turn) {
                        break;
                    }
                    open = Some(Open {
                        turn_id: turn.to_owned(),
                        prompt_id: text(&msg, "promptId").map(str::to_owned),
                        turn_seq: if kind == "turn_started" { seq } else { 0 },
                        adopted,
                    });
                    // A `turn_started` is what it is; a `user_message` may have one before it.
                    if kind == "turn_started" {
                        break;
                    }
                }
            }
        }
        self.open = open;
        self.seeded = true;
    }
}

impl Hub {
    /// Before mux record `kind`/`msg` goes in (under the append lock): when it opens a turn
    /// while another is open, that one's `superseded` end goes in first, and a client waiting
    /// on its prompt hears it. Returns the result written, for tests.
    pub(super) fn end_replaced_turn(
        &self,
        session: &Session,
        kind: &str,
        msg: &Value,
        at: Option<u64>,
        notify: bool,
    ) -> Option<Value> {
        opens(kind, msg)?;
        let needs_seed =
            session.open_turns.lock().unwrap_or_else(|e| e.into_inner()).needs_seed(kind, msg);
        if needs_seed {
            let back = self.turn_records_back(session);
            session.open_turns.lock().unwrap_or_else(|e| e.into_inner()).seed(back);
        }
        let result =
            session.open_turns.lock().unwrap_or_else(|e| e.into_inner()).ends_before(kind, msg)?;
        tracing::info!(
            session = %session.id,
            turn = ?result.get("turnId"),
            by = ?result.get("supersededBy"),
            reason = ?result.get("reason"),
            "turn replaced with no end: ended superseded"
        );
        let (_, stored) =
            self.append_at_locked(session, "mux", RESULT, result.clone(), None, at, false, notify);
        if !stored {
            // Not in the log: the tracker still holds it open, and the next opener tries again.
            return None;
        }
        // A client waiting on its prompt (a resend, `prompt_outcome`) hears it ended.
        if let Some(prompt) = result.get("promptId").and_then(Value::as_str) {
            let outcome = session
                .prompts
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .iter()
                .find(|(id, _)| id == prompt)
                .map(|(_, o)| o.clone());
            if let Some(outcome) = outcome {
                let answer = json!({
                    "stopReason": "cancelled",
                    "_meta": {"acpmux": {"promptId": prompt, "turnId": result.get("turnId"), "status": SUPERSEDED, "supersededBy": result.get("supersededBy"), "reason": result.get("reason")}},
                });
                super::prompt_ledger::settle_once(&outcome, Ok(answer));
            }
        }
        Some(result)
    }

    /// After mux record `kind`/`msg` was stored at `seq`.
    pub(super) fn note_turn_record(&self, session: &Session, kind: &str, msg: &Value, seq: u64) {
        if KINDS.contains(&kind) {
            session.open_turns.lock().unwrap_or_else(|e| e.into_inner()).step(kind, msg, seq);
        }
    }

    /// The chat's turn records, newest first, read back to the newest `turn_result` at most.
    fn turn_records_back(&self, session: &Session) -> Vec<(String, Value, u64)> {
        let mut back = Vec::new();
        let _ = self.store.scan_back_read(
            false,
            &session.id,
            0,
            u64::MAX,
            &|dir, kind| dir != b"mux" || !KINDS.iter().any(|k| k.as_bytes() == kind),
            &mut |record| {
                if record.dir != "mux" {
                    return true;
                }
                // An end, or a start, decides the seed: nothing older is read.
                let last = matches!(record.kind.as_str(), RESULT | "turn_started");
                back.push((record.kind, record.msg, record.seq));
                !last && back.len() < 4096
            },
        );
        back
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "turn_terminal_tests.rs"]
mod tests;
