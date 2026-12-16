use super::*;

/// A condition acknowledged by this session. The journal keeps this state across restarts.
#[derive(Debug, Clone)]
pub(super) struct InboxAck {
    pub(super) condition: String,
    pub(super) actor: String,
    pub(super) why: Option<String>,
    pub(super) at: u64,
    pub(super) severity: u8,
    pub(super) causes: Vec<String>,
}

pub(in crate::hub) fn item_condition(item: &Item) -> Option<String> {
    if let Some(notice) = item.tool_notice.as_ref() {
        return notice_key(notice);
    }
    let notice = crate::notice_read::read(&item.text)?;
    notice_key(&notice)
}

/// The line a notice ends with that says how its senders get an answer, or None when none can:
/// a sender that waits gets this turn's reply; any other session, `inbox_reply` or the send tool
/// (`acpmux send`); a subagent only the reply to its own send. Without it the round-2 eval's
/// receiver tried its harness's own SendMessage, failed, and answered with apologies.
///
/// A question nobody waits for is answered with the send tool too, never with the turn's text:
/// that text is the chat's own, drawn in its pane as if to the person who reads it. Leo,
/// 2026-12-09, reading a coordinator's answer to another agent in its chat: "idk why you're
/// sending this in the thing to me tho instead of just purely as the acpmux send". So the turn
/// ends silently, or with one line for the person when something changed for them
/// ([`SILENT_END`]).
pub(super) fn reply_hint(items: &[&Item]) -> Option<String> {
    let mut waiting: Vec<String> = Vec::new();
    let mut later: Vec<String> = Vec::new();
    let mut leads: Vec<String> = Vec::new();
    fn add(list: &mut Vec<String>, name: String) {
        if !list.contains(&name) {
            list.push(name);
        }
    }
    for item in items {
        let session = item.from_session.is_some() && !item.from.is_empty();
        let sub = subagent_label(&item.sender);
        let shown = || match &sub {
            Some(sub) => format!("{}'s {sub}", item.from),
            None => display_sender(&item.sender, &item.from),
        };
        if reader_waits(item) {
            add(&mut waiting, shown());
        } else if session && sub.is_none() {
            add(&mut later, item.from.clone());
        }
        if session && sub.is_some() {
            add(&mut leads, item.from.clone());
        }
    }
    let mut parts = Vec::new();
    if !waiting.is_empty() {
        parts.push(format!(
            "Your reply to this turn goes back to {}, waiting for it.",
            waiting.join(", ")
        ));
    }
    for name in &later {
        parts.push(format!(
            "To answer {name}, inbox_reply or the send tool (to: \"{name}\"); `acpmux send \
             {name}` in a shell only without them."
        ));
    }
    for lead in &leads {
        parts.push(format!(
            "A subagent reads only the reply to its own send; the send tool (to: \"{lead}\") \
             reaches {lead} itself."
        ));
    }
    if !later.is_empty() || !leads.is_empty() {
        parts.push(SILENT_END.to_owned());
    }
    (!parts.is_empty()).then(|| {
        format!("Reply with acpmux, not your harness's own messaging: {}", parts.join(" "))
    })
}

/// How a turn that answers another agent with the send tool ends ([`reply_hint`]): its text
/// reaches no agent, and the person reads it as said to them.
pub(super) const SILENT_END: &str = "Your turn's text goes to no agent: the person reads it \
as said to them. Then end your turn silently, or with one line for the person only if something \
changed for them.";

/// What the inbox does now.
#[derive(Clone, Copy)]
enum Next {
    Nothing,
    /// A steer into the running turn.
    Steer,
    /// A turn of its own, now.
    Wake,
    /// A turn of its own at this time.
    WakeAt(u64),
}

impl Hub {
    /// Acknowledge the condition represented by a thread or prompt id for this session.
    pub fn inbox_ack(
        self: &Arc<Self>,
        session: &Arc<Session>,
        target: &str,
        why: Option<&str>,
    ) -> Result<Value, RpcError> {
        let (ack, thread) = {
            let mut inbox = session.inbox();
            let (thread, from, tool_notice, text) = {
                let item = inbox
                    .items
                    .iter()
                    .rev()
                    .find(|i| i.prompt_id == target || i.thread == target)
                    .ok_or_else(|| {
                        RpcError::invalid_params("inbox.ack_target: no matching prompt or thread")
                    })?;
                (
                    item.thread.clone(),
                    item.from.clone(),
                    item.tool_notice.clone(),
                    item.text.clone(),
                )
            };
            let notice = tool_notice.or_else(|| crate::notice_read::read(&text));
            let Some(notice) = notice else {
                return Err(RpcError::invalid_params(
                    "inbox.ack_notice: target has no condition notice",
                ));
            };
            let sender = notice.get("sender").and_then(Value::as_str).unwrap_or(&from);
            let title = notice.get("title").and_then(Value::as_str);
            let condition = notice.get("condition").and_then(Value::as_str);
            let key = page_rule::key_for(sender, title, condition);
            let severity = match notice.get("severity").and_then(Value::as_str) {
                Some("fire") => 2,
                Some("warn") => 1,
                _ => 0,
            };
            let ack = InboxAck {
                condition: key.clone(),
                actor: session.read_meta(|m| m.name.clone()),
                why: why.map(str::trim).filter(|w| !w.is_empty()).map(str::to_owned),
                at: now_ms(),
                severity,
                causes: page_rule::causes_for(condition, title),
            };
            inbox.acks.insert(key, ack.clone());
            (ack, thread)
        };
        self.append(
            session,
            "mux",
            "inbox_acked",
            json!({"condition": ack.condition, "actor": ack.actor, "why": ack.why,
                   "at": ack.at, "severity": ack.severity, "causes": ack.causes}),
        );
        self.inbox_review(session);
        Ok(json!({"sessionId": session.id, "threadId": thread, "condition": ack.condition,
                  "ackedBy": ack.actor, "ackedAt": ack.at, "why": ack.why}))
    }
}
