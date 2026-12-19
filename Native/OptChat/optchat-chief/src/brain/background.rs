//! A turn Claude Code runs on its own in a Chief turn session (acpmux
//! `background_turn`: a background task ended, most often a call the steer
//! deadline moved to the background so a person's message is read at once,
//! `steer.rs`). Its answer is the Chief's report of that work, and the person
//! waits for it: the brain folds the bracket when it ends and posts its
//! words in the conversation the turn answered, unless the Chief posted with
//! its own `send` there. Before, the answer stayed in the session and the
//! next Chief turn skipped it, so a promised report never came (review of the
//! background move, 2026-11-19).
//!
//! Sessions followed: the kept turn session, and a turn session that runs
//! moved work but is not kept (`Draining`): it is not ended until its
//! background turn ends, then it is.
//!
//! The Chief's `stop` in such a turn ends it: the session is cancelled once
//! no tool call runs (the `stop` call itself), and its end posts nothing.
//! Before, `stop` there was a noop ("no turn is running") and the model
//! wrote on, a summary or `NO_REPLY`, about 5 s each time (Leo's Chief,
//! Dec 7-13: 6 times).

use std::time::{Duration, Instant};

use super::{Brain, Log};
use crate::acpmux::AgentPort;
use crate::fold::TurnFold;

/// How long the cancel waits for the session's running tool call (the
/// `stop` call) to end before it cancels anyway.
const STOP_TOOL_WAIT: Duration = Duration::from_secs(5);
const STOP_READ_EVERY: Duration = Duration::from_millis(50);

/// A turn session that is not kept but still runs work its turn moved to
/// the background: followed until that work's background turn ends.
#[derive(Clone, Debug)]
pub(super) struct Draining {
    pub session: String,
    /// The last event its turn folded.
    pub after: u64,
    pub conversation: Option<String>,
}

impl Brain {
    /// acpmux says a turn Claude Code ran on its own in session `session`
    /// started or ended (`state`).
    pub(super) fn on_background_turn(&mut self, session: &str, state: &str) {
        if state == "started" {
            if self.follows(session) {
                self.background_live = Some(session.to_owned());
            }
            return;
        }
        if state != "ended" {
            return;
        }
        if self.background_live.as_deref() == Some(session) {
            self.background_live = None;
        }
        let kept = self
            .kept
            .as_ref()
            .filter(|k| k.kept.session == session)
            .map(|k| (k.kept.after, k.conversation.clone()));
        let draining = self.draining.iter().position(|d| d.session == session);
        let (after, conversation) = match (kept, draining) {
            (Some(k), _) => k,
            (None, Some(i)) => (
                self.draining[i].after,
                self.draining[i].conversation.clone(),
            ),
            (None, None) => return,
        };
        let events = match self.agents.events(session, after) {
            Ok(events) => events,
            Err(e) => {
                (self.log)(&format!("reading the turn session's background turn: {e}"));
                return;
            }
        };
        self.finish_background(session, after, conversation, draining, &events);
    }

    /// Catch up a report that could already have ended while the old
    /// listener owned the route. Never wait on an unreliable history
    /// socket on the brain's input thread.
    pub(super) fn check_draining(&self, session: String, after: u64) {
        let agents = self.agents.clone();
        let tx = self.tx.clone();
        let log = self.log.clone();
        let started = std::thread::Builder::new()
            .name("chief-background-catchup".into())
            .spawn(move || match agents.events(&session, after) {
                Ok(events) => {
                    let _ = tx.send(super::Input::DrainingEvents {
                        session,
                        after,
                        events,
                    });
                }
                Err(e) => log(&format!(
                    "reading the moved command's background report: {e}"
                )),
            });
        if let Err(e) = started {
            (self.log)(&format!("starting background catch-up: {e}"));
        }
    }

    pub(super) fn recovered_background(
        &mut self,
        session: &str,
        after: u64,
        events: &[cmux_chief::acp::AcpmuxEvent],
    ) {
        // An actual end event or a reconnect may already have posted
        // this result and retired the session.
        let Some(i) = self
            .draining
            .iter()
            .position(|d| d.session == session && d.after == after)
        else {
            return;
        };
        let conversation = self.draining[i].conversation.clone();
        self.finish_background(session, after, conversation, Some(i), events);
    }

    fn finish_background(
        &mut self,
        session: &str,
        after: u64,
        conversation: Option<String>,
        draining: Option<usize>,
        events: &[cmux_chief::acp::AcpmuxEvent],
    ) {
        let mut fold = TurnFold::following(after);
        for event in events {
            fold.apply(event);
            if fold.ended().is_some() {
                break;
            }
        }
        // Only a bracket that ended: one still open is the next event's.
        if fold.ended().is_none() {
            return;
        }
        let end = fold.seq();
        if let Some(k) = self.kept.as_mut().filter(|k| k.kept.session == session) {
            k.kept.after = end;
            k.moved = false;
        }
        if let Some(i) = draining {
            let d = self.draining.remove(i);
            if let Err(e) = self.agents.end_session(&d.session) {
                (self.log)(&format!("ending turn session {}: {e}", d.session));
            }
        }
        if self.background_stopped.as_deref() == Some(session) {
            self.background_stopped = None;
            (self.log)(&format!(
                "the turn session {session}'s own turn was ended by stop; nothing posted"
            ));
            return;
        }
        let text = fold.final_text().unwrap_or_default();
        let posted = fold.posted_itself();
        if self.trace.is_on() {
            self.trace.emit(
                "background.reply",
                serde_json::json!({"session": session, "after": after, "posted_itself": posted,
                                   "reply": self.trace.text(&text)}),
            );
        }
        if posted || text.trim().is_empty() || text.trim() == "NO_REPLY" {
            return;
        }
        let Some(conversation) = conversation.or_else(|| self.state.conversation.clone()) else {
            return;
        };
        (self.log)(&format!(
            "the turn session {session} answered a background task on its own; posting its reply"
        ));
        // A turn reply's key form (`turn:optchat:`): the transcript, the
        // reply ledger and the outbox know it as the Chief's own words.
        let key = format!("turn:optchat:background:{session}:{after}");
        self.state
            .outbox
            .push(super::reply_entry(conversation, &key, &text));
        self.save();
        self.flush_outbox();
    }

    /// Whether `session` is followed: the kept turn session or a draining one.
    fn follows(&self, session: &str) -> bool {
        self.kept
            .as_ref()
            .is_some_and(|k| k.kept.session == session)
            || self.draining.iter().any(|d| d.session == session)
    }

    /// The `stop` tool while `session` runs a turn of its own: cancels it
    /// once no tool call runs (on a thread: the `stop` call returns first),
    /// and its end posts nothing.
    pub(super) fn stop_background_turn(&mut self, session: String) -> String {
        if self.background_stopped.as_deref() != Some(session.as_str()) {
            self.background_stopped = Some(session.clone());
            let after = self
                .kept
                .as_ref()
                .filter(|k| k.kept.session == session)
                .map(|k| k.kept.after)
                .or_else(|| {
                    self.draining
                        .iter()
                        .find(|d| d.session == session)
                        .map(|d| d.after)
                })
                .unwrap_or(0);
            let agents = self.agents.clone();
            let log = self.log.clone();
            let spawned = std::thread::Builder::new()
                .name("chief-background-stop".into())
                .spawn(move || cancel_when_no_tool_runs(&*agents, &session, after, &log));
            if let Err(e) = spawned {
                (self.log)(&format!("starting the background turn's cancel: {e}"));
            }
        }
        "outcome: done. the turn Claude Code runs on its own ends now; nothing more is posted"
            .to_owned()
    }

    /// acpmux is connected again: its new link has no event of the sessions
    /// the old one followed, so read each followed session once for a
    /// background turn that ended meanwhile.
    pub(super) fn catch_up_background(&mut self) {
        let mut sessions: Vec<String> = self.draining.iter().map(|d| d.session.clone()).collect();
        if let Some(k) = self.kept.as_ref() {
            sessions.push(k.kept.session.clone());
        }
        for session in sessions {
            self.on_background_turn(&session, "ended");
        }
    }
}

/// Cancels `session`'s own turn once no tool call of it runs, or after
/// [`STOP_TOOL_WAIT`]; not when the turn already ended.
fn cancel_when_no_tool_runs(agents: &dyn AgentPort, session: &str, after: u64, log: &Log) {
    let deadline = Instant::now() + STOP_TOOL_WAIT;
    loop {
        match agents.events(session, after) {
            Ok(events) => {
                let mut fold = TurnFold::following(after);
                for event in &events {
                    fold.apply(event);
                    if fold.ended().is_some() {
                        return;
                    }
                }
                if !fold.tool_running() {
                    break;
                }
            }
            Err(e) => {
                log(&format!("reading {session} before its cancel: {e}"));
                break;
            }
        }
        if Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(STOP_READ_EVERY);
    }
    if let Err(e) = agents.cancel(session) {
        log(&format!("cancelling {session}'s own turn: {e}"));
    }
}
