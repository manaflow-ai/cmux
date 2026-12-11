//! One text from a script to sessions all over the fleet: refused past [`LIMIT`] other-machine
//! sessions in [`WINDOW`].
//!
//! A send no session made (a timer, a cron script, a boot hook: no proven caller, not the
//! person) that puts the same text to more than [`LIMIT`] distinct sessions on other machines
//! within [`WINDOW`] is refused from the next new session on. That is the shape of a script that
//! read `acpmux ls --json`, which lists every machine's sessions, and sent to each row: a restart
//! notice meant for one machine's own sessions woke 49 unrelated chats on other machines, in four
//! waves on one day, each as a question. Every message the sender named was delivered as asked;
//! the target list was wrong.
//!
//! Untouched: a session's own sends (an agent's broadcast is its own call), the person's, a team
//! `@address` (the hub's fan-out, made for this), a session on this machine, and up to
//! [`LIMIT`] other-machine sessions per text. A sender that means the fleet passes `--fanout-ok`
//! (`_meta.acpmux.fanoutOk`). A target already counted for the text passes again, so a retry, a
//! resend and the outbox's own delivery of a queued send are never refused for the count they
//! made. Over the 24 hours before this guard, the only senders past the limit were the stale
//! boot hooks; the fleet's own tools peaked at 6 sessions, each with its own text.
//!
//! The record is in memory, one per daemon (`Hub::script_fanout`), and bounded: [`MAX_TEXTS`]
//! texts, the oldest dropped. It lives on the hub, not in a process static, so each test's hub
//! counts only its own sends: one static made every outbox test that sends the same text to a
//! far session share one count, and the ninth such test was refused.
//!
//! [`check`] is the send-side gate: both ways a send leaves call it, `send_queue` (`outbox.rs`
//! `queue`: every `--no-wait`, classed and agent send) and a waiting `session/prompt` to a peer's
//! session (`peer_forward.rs` `forward`), so the text is refused on the sending daemon before any
//! of it leaves. A send the outbox queued and delivers later counts again under the same target,
//! which passes.

use super::*;
use std::collections::{HashMap, HashSet};

/// How many sessions on other machines one text from a script may reach in [`WINDOW`].
pub(crate) const LIMIT: usize = 8;
/// How far back the sessions a text reached count, in ms.
pub(crate) const WINDOW: u64 = 10 * 60 * 1000;
/// How many texts the record holds at once.
const MAX_TEXTS: usize = 1024;
/// The `_meta.acpmux` key a sender sets to send one text to the fleet on purpose.
pub(crate) const FANOUT_OK_META: &str = "fanoutOk";

/// One text's sends in the window: each target with when it was last sent, and its machine.
#[derive(Default)]
struct Sent {
    targets: HashMap<String, (u64, String)>,
    last: u64,
}

/// The record of the texts scripts sent to other machines (`script_fanout`).
#[derive(Default)]
pub(crate) struct Fanout {
    texts: HashMap<String, Sent>,
}

/// A send the record refuses: how many sessions and machines the text already reached.
#[derive(Debug, PartialEq)]
pub(crate) struct Refused {
    pub sessions: usize,
    pub machines: usize,
}

impl Refused {
    /// What the sender reads.
    pub(crate) fn message(&self) -> String {
        format!(
            "one text to {} sessions on {} other machines from a script; did ls list every machine? \
             pass --machine local, or send to a team @address (--fanout-ok sends it to all of \
             them on purpose)",
            self.sessions + 1,
            self.machines,
        )
    }
}

/// The digest a text is counted under.
pub(crate) fn text_key(text: &str) -> String {
    crate::sha256::sha256_hex(text.as_bytes())
}

impl Fanout {
    /// Count a send of the text `key` to `target` on `machine` at `now`, or refuse it: a target
    /// the text did not reach in the window, once it reached [`LIMIT`] others.
    pub(crate) fn admit(
        &mut self,
        key: &str,
        target: &str,
        machine: &str,
        now: u64,
    ) -> Result<(), Refused> {
        let since = now.saturating_sub(WINDOW);
        if !self.texts.contains_key(key) && self.texts.len() >= MAX_TEXTS {
            self.texts.retain(|_, s| s.last > since);
            if self.texts.len() >= MAX_TEXTS
                && let Some(oldest) =
                    self.texts.iter().min_by_key(|(_, s)| s.last).map(|(k, _)| k.clone())
            {
                self.texts.remove(&oldest);
            }
        }
        let sent = self.texts.entry(key.to_owned()).or_default();
        sent.targets.retain(|_, (at, _)| *at > since);
        if !sent.targets.contains_key(target) && sent.targets.len() >= LIMIT {
            let machines: HashSet<&str> = sent.targets.values().map(|(_, m)| m.as_str()).collect();
            let mut machines = machines.len();
            if !sent.targets.values().any(|(_, m)| m == machine) {
                machines += 1;
            }
            return Err(Refused { sessions: sent.targets.len(), machines });
        }
        sent.targets.insert(target.to_owned(), (now, machine.to_owned()));
        sent.last = now;
        Ok(())
    }
}

/// The text of a `session/prompt` request's text blocks, which the record counts by.
pub(crate) fn prompt_text(request: &serde_json::Value) -> String {
    request
        .get("prompt")
        .and_then(serde_json::Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|b| b.get("text").and_then(serde_json::Value::as_str))
        .collect::<Vec<_>>()
        .join("\n\n")
}

/// Whether the request's sender asked to send it to the fleet on purpose.
pub(crate) fn fanout_ok(request: &serde_json::Value) -> bool {
    request.pointer(&format!("/_meta/acpmux/{FANOUT_OK_META}"))
        == Some(&serde_json::Value::Bool(true))
}

/// Refuse `request` to `target` when a script on this machine already sent its text to the
/// limit of other-machine sessions; else count it. Passes at once for a session's send, the
/// person's, a peer daemon's forward, a team `@address`, a session here and `--fanout-ok`.
pub(super) fn check(hub: &Hub, conn: &Conn, request: &Value, target: &str) -> Result<(), RpcError> {
    if conn.origin != Origin::Local
        || conn.is_person()
        || conn.caller().is_some()
        || target.starts_with('@')
        || fanout_ok(request)
        || hub.resolve(target).is_ok()
    {
        return Ok(());
    }
    let machine = match hub.resolve_remote(target) {
        Some((peer, _, _)) => peer.name.clone(),
        None => target.split_once('/').map_or("", |(host, _)| host).to_owned(),
    };
    let key = text_key(&prompt_text(request));
    let now = crate::store::now_ms();
    let admitted = hub
        .script_fanout
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .admit(&key, target, &machine, now);
    admitted.map_err(|refused| {
        tracing::warn!(
            target,
            sessions = refused.sessions,
            machines = refused.machines,
            "script fan-out refused"
        );
        RpcError::invalid_params(refused.message()).with_data(json!({
            "reason": "send.script_fanout",
            "session": target,
            "sessions": refused.sessions,
            "machines": refused.machines,
            "limit": LIMIT,
        }))
    })
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "script_fanout_tests.rs"]
mod tests;
