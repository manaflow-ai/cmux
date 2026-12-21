//! Read the gap between prompts on the turn thread. A missed wake must
//! neither hide an earlier report nor make it the answer to the new prompt.

use super::{Entry, Kind, Reuse, TurnFold};
use crate::acpmux::AgentPort;
use crate::brain::Input;
use cmux_chief::acp::{AcpmuxEvent, SessionStatus};
use optchat_host::OptChat;

impl Reuse {
    pub(super) fn hand_off(&self, after: u64, completed: Option<Vec<AcpmuxEvent>>) {
        self.transfer(after, completed, None);
    }

    /// A successful dequeue leaves all earlier background tasks with
    /// the old reader. It grants no rights to answer foreground cards.
    pub(super) fn transfer(
        &self,
        after: u64,
        completed: Option<Vec<AcpmuxEvent>>,
        queued: Option<(u64, std::collections::BTreeSet<String>, String)>,
    ) {
        let _ = self.reports.send(Input::BetweenPrompts {
            queued,
            session: self.kept.session.clone(),
            after,
            conversation: self.conversation.clone(),
            completed,
        });
    }

    /// Hand an unfinished or unreadable gap to the normal independent
    /// reader. A wholly closed bracket can be delivered without losing
    /// the harness context. Other agents' unbracketed messages stay notes
    /// as before (issue 74440).
    pub(super) fn before_prompt(
        &self,
        agents: &dyn AgentPort,
        chat: &OptChat,
        key: &str,
        log: &dyn Fn(&str),
    ) -> Option<u64> {
        let session = &self.kept.session;
        let after = self.kept.after;
        let hand_off = |completed| self.hand_off(after, completed);
        let ready = matches!(
            agents.session(session),
            Ok(Some(s)) if matches!(s.status, SessionStatus::Ready | SessionStatus::Idle)
        );
        if !ready {
            log(&format!(
                "turn {key}: kept session {session} unavailable, following it separately"
            ));
            hand_off(None);
            return None;
        }
        let events = match agents.events(session, after) {
            Ok(events) => events,
            Err(e) => {
                log(&format!(
                    "turn {key}: reading the kept session's events: {e}"
                ));
                hand_off(None);
                return None;
            }
        };
        let Some(last) = events.iter().map(|e| e.seq).max().filter(|s| *s > after) else {
            return Some(after);
        };
        let Some(closed) = closed_reports(&events, after) else {
            hand_off(None);
            return None;
        };
        let entries = super::between_turn_entries(&events, after);
        if super::append_folded(chat, session, &entries, last, Vec::new(), log).is_err() {
            hand_off(None);
            return None;
        }
        if closed {
            hand_off(Some(events));
        }
        Some(last)
    }
}

/// None means the session may still be busy. A process can outlive a
/// complete report from another tool, so always follow it independently.
fn closed_reports(events: &[AcpmuxEvent], after: u64) -> Option<bool> {
    let mut ordinary = false;
    let mut open = false;
    let mut closed = false;
    let mut agents = crate::fold::AgentTasks::default();
    for e in events.iter().filter(|e| e.valid && e.seq > after) {
        if agents.moved(e).is_some() {
            return None;
        }
        if e.dir != "mux" {
            continue;
        }
        match e.kind.as_str() {
            "user_message" | "turn_started" if !open => ordinary = true,
            "turn_end" | "turn_error" if !open => ordinary = false,
            "process_update"
                if e.msg
                    .get("process")
                    .is_some_and(crate::fold::follows_process) =>
            {
                return None;
            }
            "background_turn" => match e.msg["state"].as_str() {
                Some("started") if !open => open = true,
                Some("ended") if open => {
                    open = false;
                    closed = true;
                }
                _ => return None,
            },
            _ => {}
        }
    }
    (!open && !ordinary).then_some(closed)
}

impl TurnFold {
    pub(super) fn between_after(&self) -> Option<u64> {
        let gap = self.between.as_deref()?;
        gap.reply_after()
            .into_iter()
            .chain(gap.active_after())
            .chain(gap.terminal_after())
            .chain(gap.completed_after)
            .min()
    }

    fn notes(out: &mut Vec<Entry>, entries: Vec<Entry>) {
        for e in entries {
            out.push(match e.kind {
                Kind::Talk => Entry {
                    kind: Kind::Note,
                    text: format!(
                        "[between turns] The turn session answered this outside a turn; it was not posted: {}",
                        e.text
                    ),
                },
                _ => e,
            });
        }
    }

    /// Earlier tools and notes belong in history, never in this
    /// prompt's answer or costs.
    pub(super) fn record_between(&mut self, event: &AcpmuxEvent, out: &mut Vec<Entry>) {
        if event.dir == "mux" && event.kind == "user_message" {
            self.finish_between(out);
            let text = crate::agent_chat::prompt_text(&event.msg);
            if !text.is_empty() {
                out.push(Entry {
                    kind: Kind::Note,
                    text: format!(
                        "[between turns] The turn session got this outside a turn: {text}"
                    ),
                });
            }
            return;
        }
        let after = self.seq();
        let gap = self
            .between
            .get_or_insert_with(|| Box::new(Self::after(after)));
        Self::notes(out, gap.apply(event));
    }

    pub(super) fn finish_between(&mut self, out: &mut Vec<Entry>) {
        if let Some(mut gap) = self.between.take() {
            Self::notes(out, gap.finish(None));
        }
    }
}

/// A bracket that finishes before our admission is an independent
/// reply. Send it to the durable outbox before moving the foreground
/// progress receipt. Retaining its old cursor as the new turn's history
/// position would repeat the intervening tools on the next question.
pub(super) struct Admission<'a> {
    owner: &'a Reuse,
    after: u64,
    bracket: Option<Vec<AcpmuxEvent>>,
}

impl<'a> Admission<'a> {
    pub(super) fn new(owner: &'a Reuse, after: u64) -> Self {
        Self {
            owner,
            after,
            bracket: None,
        }
    }
    fn observe(&mut self, e: &AcpmuxEvent) {
        let boundary = e.dir == "mux" && e.kind == "background_turn";
        if boundary && e.msg.get("state").and_then(|s| s.as_str()) == Some("started") {
            self.bracket.get_or_insert_with(Vec::new);
        }
        if let Some(events) = &mut self.bracket {
            events.push(e.clone());
            if boundary && e.msg.get("state").and_then(|s| s.as_str()) == Some("ended") {
                self.owner.hand_off(self.after, self.bracket.take());
                self.after = e.seq;
            }
        }
    }
}

/// A user_message can precede an earlier turn's end. Wait for the
/// matching turn_started even across page boundaries. Unkeyed inbox
/// and background turns cannot claim this host's explicit prompt ID.
pub(super) fn before_start(
    waiting: &mut Option<Admission<'_>>,
    prompt: &str,
    fold: &mut TurnFold,
    event: &AcpmuxEvent,
    out: &mut Vec<Entry>,
) -> bool {
    let Some(gap) = waiting else { return false };
    if !event.valid || event.seq <= fold.seq() {
        return true;
    }
    let ours = event.msg.get("promptId").and_then(|v| v.as_str()) == Some(prompt);
    if event.dir == "mux" && event.kind == "turn_started" && ours {
        fold.finish_between(out);
        // Send on the same channel before progress clears the old
        // receipt. The journal recovers this boundary if we crash.
        let _ = gap.owner.reports.send(crate::brain::Input::EarlierWork {
            session: gap.owner.kept.session.clone(),
            start: event.seq,
            through: fold.earlier_through,
            tools: fold.earlier_tools.clone(),
        });
        if gap.bracket.is_some() {
            fold.background_after.get_or_insert(gap.after);
        }
        *waiting = None;
        return false;
    }
    if fold.after_withdrawal(event, prompt) {
        // Only the independent reader can still publish work here.
        fold.skip_foreign_ask(event.seq);
        return true;
    }
    if event.dir != "mux" || event.kind != "user_message" || !ours {
        fold.record_between(event, out);
    }
    fold.observe_before_start(event);
    if !fold.earlier_caller_changed() {
        gap.observe(event);
    }
    true
}
