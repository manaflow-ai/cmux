//! A step acpmux stops on its own names what stopped it (Leo, 2026-12-01: "im not the one
//! interrupting you dude it's an api error" and "you guys need to fix the message so it doesnt
//! look like "I" have personally told you to stop.").
//!
//! Claude Code answers every `interrupt` as if the person stopped it: the step's tool result says
//! "The user doesn't want to proceed with this tool use ... STOP what you are doing and wait for
//! the user to tell you how to proceed" (with "The instruction to stop and wait still stands"
//! after a call stopped while it ran), or the turn ends at `[Request interrupted by user]`. That
//! text is Claude Code's own and no request field changes it, so what the model reads next says
//! what the stop was. A steer sent now says it after its words (`steer_batch.rs`
//! `STEP_STOPPED_NOTE`). A step stopped for a line already waiting (`MUX_STEP_NOW` with a
//! [`STEP_CAUSE`], the hub's unread blocker, `hub/urgent_steer.rs`) had nothing after the stop
//! but that line as written: the coordinator on cosmic-gray read it three times on 2026-12-01
//! (13:56Z, 14:22Z, 14:35Z) as the person's stop order, and told the person they had stopped it.
//!
//! So such a stop first drops every waiting line (Claude Code's `cancel_async_message`), then
//! writes them again in order, the first with [`cut_note`] after its words, and only then stops
//! the step: Claude Code runs the lines it holds after the stop, so the note is the first thing
//! the model reads after the stop's text. A line Claude Code read first stands: the step ended
//! by itself at a tool boundary, so nothing is stopped (`interrupted: false`). A Claude Code that
//! cannot drop a line (`no_drop`) gets the plain stop, as before. Messages that come meanwhile
//! go in at once as lines of their own and never join a line being dropped. The person's own
//! Send now (no cause) stops the step as before: they did ask for it.
//!
//! The hub says the same for a turn it ends on its own (an API error, a stall, a policy), in the
//! next prompt it writes to any harness (`hub/cut_cause.rs`).

use super::steer_batch::Part;
use super::*;

/// The `MUX_STEP_NOW` param that says acpmux, not the person, stops the step, and why.
pub const STEP_CAUSE: &str = "cause";

/// What the model reads after a stop the person did not ask for: what made it, and that no one
/// asked it to stop or wait. Never says "user" (the word Claude Code's own text blames);
/// `cause` reads after "came from".
pub fn cut_note(cause: &str) -> String {
    format!(
        "[acpmux] The interruption before this message, and any text with it that says you \
         were stopped or should wait, came from {cause}, not from the person: no one asked you \
         to stop or to wait. Go on with your work."
    )
}

/// A stop acpmux makes for waiting lines, while Claude Code answers their drops.
#[derive(Debug)]
pub(super) struct Renote {
    /// The `MUX_STEP_NOW` request, answered by the stop's ack or `interrupted: false`.
    pub(super) id: Id,
    /// What stops the step ([`STEP_CAUSE`]).
    cause: String,
    /// The waiting lines in Claude Code's order, each with its drop's answer once it came:
    /// `Some(true)` dropped, `Some(false)` read first or refused.
    lines: Vec<(String, Option<bool>)>,
    /// A drop was refused (`no_drop`): the line stands and the step is stopped plainly.
    refused: bool,
}

fn renote_request(uuid: &str) -> Value {
    json!({
        "type": "control_request",
        "request_id": format!("renote-{uuid}"),
        "request": {"subtype": "cancel_async_message", "message_uuid": uuid},
    })
}

impl Translator {
    /// `MUX_STEP_NOW` with a [`STEP_CAUSE`]: drops the waiting lines to write them again with
    /// [`cut_note`] before the stop (module docs). The caller checked a turn runs, a line waits
    /// and no foreground subagent would die with the step.
    pub(super) async fn step_now_with_cause(&self, id: &Id, cause: &str) -> Outbound {
        let mut batches = self.batches.lock().await;
        if batches.no_drop {
            drop(batches);
            return Outbound::Lines(vec![self.step_interrupt(Some(id))]);
        }
        // A line already being written again: asked again later (`hub/urgent_steer.rs`).
        if batches.rewrite.is_some() || batches.renote.is_some() {
            return Outbound::Reply(Message::ok(id.clone(), json!({"interrupted": false})));
        }
        let steers = self.steers.lock().await;
        let mut lines: Vec<(String, Option<bool>)> = Vec::new();
        for (uuid, _) in steers.iter() {
            if !lines.iter().any(|(u, _)| u == uuid) {
                lines.push((uuid.clone(), None));
            }
        }
        if lines.is_empty() {
            return Outbound::Reply(Message::ok(id.clone(), json!({"interrupted": false})));
        }
        let asks = lines.iter().map(|(uuid, _)| renote_request(uuid)).collect();
        batches.renote =
            Some(Renote { id: id.clone(), cause: cause.to_owned(), lines, refused: false });
        Outbound::Lines(asks)
    }

    /// Claude Code's answer to the drop of line `uuid` (`renote-<uuid>`). Once every waiting
    /// line is answered: the dropped ones go in again in order, the first with the note, then
    /// the stop.
    pub(super) async fn renoted(&self, uuid: &str, ok: bool, inner: &Value) -> Vec<Message> {
        let mut batches = self.batches.lock().await;
        let Some(renote) = batches.renote.as_mut() else { return Vec::new() };
        let Some(at) = renote.lines.iter().position(|(u, a)| u == uuid && a.is_none()) else {
            return Vec::new();
        };
        let cancelled = ok && inner.get("cancelled").and_then(Value::as_bool) == Some(true);
        renote.lines[at].1 = Some(cancelled);
        renote.refused |= !ok;
        if renote.lines.iter().any(|(_, a)| a.is_none()) {
            return Vec::new();
        }
        let Some(renote) = batches.renote.take() else { return Vec::new() };
        batches.no_drop |= renote.refused;
        let mut steers = self.steers.lock().await;
        let dropped: Vec<String> = renote
            .lines
            .iter()
            .filter(|(u, a)| *a == Some(true) && steers.iter().any(|(s, _)| s == u))
            .map(|(u, _)| u.clone())
            .collect();
        let every = dropped.len() == renote.lines.len();
        let mut parts_of: Vec<(Vec<Part>, bool)> = Vec::new();
        let mut lost = Vec::new();
        {
            let mut written = self.line_parts.lock().await;
            for u in &dropped {
                let ids: Vec<String> =
                    steers.iter().filter(|(s, _)| s == u).map(|(_, k)| k.clone()).collect();
                steers.retain(|(s, _)| s != u);
                let batched = batches.lines.remove(u).is_some();
                match written.remove(u) {
                    Some(parts) => parts_of.push((parts, batched)),
                    // Never: every line's messages are kept (`steer_line`). Its steers go back
                    // to the hub, which writes them again.
                    None => lost.extend(ids),
                }
            }
        }
        self.steer_lines.lock().await.retain(|_, u| !dropped.contains(u));
        let mut lines = Vec::new();
        for (i, (parts, batched)) in parts_of.into_iter().enumerate() {
            let (new, mut line) = self.steer_line(&mut steers, &parts).await;
            if i == 0
                && every
                && let Some(content) =
                    line.pointer_mut("/message/content").and_then(Value::as_array_mut)
            {
                content.push(json!({"type": "text", "text": cut_note(&renote.cause)}));
            }
            if batched {
                batches.lines.insert(new, parts);
            }
            lines.push(line);
        }
        drop(steers);
        drop(batches);
        let mut out: Vec<Message> = lost
            .into_iter()
            .map(|k| Message::err(acp_id(&k), RpcError::invalid_params(STEER_NO_TURN)))
            .collect();
        if every || (dropped.is_empty() && renote.refused) {
            // Every line goes in after the stop, the first with the note; or none could be
            // dropped, and the step stops plainly, as before.
            lines.push(self.step_interrupt(Some(&renote.id)));
        } else {
            // Claude Code read a line first: its step ended by itself.
            out.push(Message::ok(renote.id, json!({"interrupted": false})));
        }
        self.stdin_replies.lock().await.extend(lines);
        out
    }
}

fn acp_id(k: &str) -> Id {
    serde_json::from_str(k).unwrap_or(Value::String(k.to_owned()))
}
