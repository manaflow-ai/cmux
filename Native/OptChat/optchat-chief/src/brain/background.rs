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

use std::collections::HashSet;
use std::time::{Duration, Instant};

use cmux_chief::acp::AcpmuxEvent;
use serde_json::Value;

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

/// Claude can move several foreground calls together. A scheduled
/// wake, an interim task update, or another shell's reply is not an
/// acknowledgement of the whole move.
#[derive(Default)]
pub(super) struct Reports {
    pub reading: bool,
    again: bool,
    /// Outstanding tool IDs, and the subset still running. A process
    /// exit and the model's subsequent report are separate records.
    pending: HashSet<String>,
    running: HashSet<String>,
    seen: HashSet<String>,
    reported: bool,
    pub retry_at: Option<Instant>,
    failures: u32,
}

impl Reports {
    fn retry(&mut self) {
        self.reading = false;
        let delay = if std::mem::take(&mut self.again) {
            0
        } else {
            250u64 << self.failures.min(7)
        };
        self.retry_at = Some(Instant::now() + Duration::from_millis(delay));
        self.failures = self.failures.saturating_add(1);
    }

    fn process(&mut self, event: &AcpmuxEvent) {
        let Some(p) = event.msg.get("process") else {
            return;
        };
        if p["origin"] != "user_backgrounded" {
            return;
        }
        let Some(tool) = p["toolCallId"].as_str().filter(|v| !v.is_empty()) else {
            return;
        };
        if self.seen.insert(tool.to_owned()) {
            self.pending.insert(tool.to_owned());
        } else if !self.pending.contains(tool) {
            // A later process_update can add the output path.
            return;
        }
        if p["state"] == "running" {
            self.running.insert(tool.to_owned());
        } else {
            self.running.remove(tool);
        }
    }

    fn result(&mut self, start: &serde_json::Map<String, Value>) {
        let cause = start.get("cause").unwrap_or(&Value::Null);
        if start.get("trigger").and_then(Value::as_str) != Some("task_notification")
            || cause["status"] == "interim"
            || cause["weight"] == "silent"
            || matches!(cause["kind"].as_str(), Some("monitor" | "subagent_step"))
        {
            return;
        }
        if !self.seen.is_empty() {
            if let Some(tool) = cause["origin"].as_str().filter(|v| !v.is_empty()) {
                if !self.pending.remove(tool) {
                    return;
                }
                self.running.remove(tool);
            } else {
                // Older translators do not name a tool. Only consume
                // calls already known to have exited.
                self.pending.retain(|tool| self.running.contains(tool));
            }
        }
        self.reported = true;
    }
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
        if self.moved_reports.contains_key(session) {
            self.check_moved(session, after);
            return;
        }
        let events = match self.agents.events(session, after) {
            Ok(events) => events,
            Err(e) => {
                (self.log)(&format!("reading the turn session's background turn: {e}"));
                return;
            }
        };
        self.finish_background(session, after, conversation, draining, &events);
    }

    /// The route can deliver an end or a reconnect while a read is
    /// outstanding. Coalesce them, but always read again in that case.
    pub(super) fn check_moved(&mut self, session: &str, after: u64) {
        let Some(reports) = self.moved_reports.get_mut(session) else {
            return;
        };
        if reports.reading {
            reports.again = true;
            return;
        }
        reports.reading = true;
        reports.retry_at = None;
        let agents = self.agents.clone();
        let tx = self.tx.clone();
        let log = self.log.clone();
        let session = session.to_owned();
        let started = std::thread::Builder::new()
            .name("chief-background-catchup".into())
            .spawn(move || {
                let mut events = Vec::new();
                let mut complete = false;
                for delay in [0, 50, 150] {
                    if delay > 0 {
                        std::thread::sleep(Duration::from_millis(delay));
                    }
                    let from = events.last().map_or(after, |e: &AcpmuxEvent| e.seq);
                    let result = agents.visit_event_pages(
                        &session,
                        from,
                        Some(Instant::now() + Duration::from_secs(5)),
                        &|| true,
                        &mut |page| events.extend(page),
                    );
                    match result {
                        Ok(()) => {
                            complete = true;
                            break;
                        }
                        Err(e) => log(&format!(
                            "reading the moved command's background report: {e}"
                        )),
                    }
                }
                let _ = tx.send(super::Input::DrainingEvents {
                    session,
                    after,
                    events,
                    complete,
                });
            });
        if let Err(e) = started {
            reports.retry();
            (self.log)(&format!("starting background catch-up: {e}"));
        }
    }

    pub(super) fn recovered_background(
        &mut self,
        session: &str,
        after: u64,
        events: &[AcpmuxEvent],
        complete: bool,
    ) {
        let Some(reports) = self.moved_reports.get_mut(session) else {
            return;
        };
        reports.reading = false;
        let again = reports.again;
        // A newer message may have moved this session from kept to
        // draining while the worker was reading. Follow its current slot.
        let draining = self
            .draining
            .iter()
            .position(|d| d.session == session && d.after == after);
        let conversation = if let Some(i) = draining {
            self.draining[i].conversation.clone()
        } else if let Some(k) = self
            .kept
            .as_ref()
            .filter(|k| k.moved && k.kept.session == session && k.kept.after == after)
        {
            k.conversation.clone()
        } else {
            return;
        };
        if !complete {
            reports.retry();
        } else if !events.is_empty() {
            reports.failures = 0;
        }
        let cursor = self.finish_background(session, after, conversation, draining, events);
        if again && let Some(report) = self.moved_reports.get_mut(session) {
            report.again = false;
            self.check_moved(session, cursor);
        }
    }

    pub(super) fn retry_reports(&mut self, now: Instant) {
        let due: Vec<_> = self
            .moved_reports
            .iter()
            .filter(|(_, r)| r.retry_at.is_some_and(|at| at <= now))
            .map(|(s, _)| s.clone())
            .collect();
        for session in due {
            let cursor = self
                .draining
                .iter()
                .find(|d| d.session == session)
                .map(|d| d.after)
                .or_else(|| {
                    self.kept
                        .as_ref()
                        .filter(|k| k.kept.session == session)
                        .map(|k| k.kept.after)
                });
            if let Some(after) = cursor {
                self.check_moved(&session, after);
            } else {
                self.moved_reports.remove(&session);
            }
        }
    }

    fn finish_background(
        &mut self,
        session: &str,
        mut after: u64,
        conversation: Option<String>,
        draining: Option<usize>,
        events: &[AcpmuxEvent],
    ) -> u64 {
        let mut fold = TurnFold::following(after);
        let mut started = None;
        for event in events.iter().filter(|e| e.valid) {
            if event.seq <= fold.seq() {
                continue;
            }
            if event.dir == "mux"
                && event.kind == "process_update"
                && let Some(reports) = self.moved_reports.get_mut(session)
            {
                reports.process(event);
            }
            if event.dir == "mux"
                && event.kind == "background_turn"
                && event.msg.get("state").and_then(Value::as_str) == Some("started")
            {
                started = Some(&event.msg);
            }
            fold.apply(event);
            if fold.ended().is_none() {
                continue;
            }
            if let Some(start) = started.take()
                && let Some(reports) = self.moved_reports.get_mut(session)
            {
                reports.result(start);
            }
            self.post_background(session, after, conversation.clone(), &fold);
            after = fold.seq();
            fold = TurnFold::following(after);
        }
        // Leave an open bracket for the next read. Process updates
        // outside it have already been recorded.
        if started.is_none() {
            after = fold.seq();
        }
        let finished = started.is_none()
            && self.moved_reports.get(session).is_some_and(|r| {
                r.retry_at.is_none() && !r.again && r.reported && r.pending.is_empty()
            });
        if let Some(k) = self.kept.as_mut().filter(|k| k.kept.session == session) {
            k.kept.after = after;
            if finished {
                k.moved = false;
            }
        }
        if let Some(i) = draining {
            self.draining[i].after = after;
            if finished {
                self.end_draining(session, after);
            }
        } else if finished {
            self.moved_reports.remove(session);
        }
        after
    }

    /// A model can start another turn or move a shell after our last
    /// read. Ask the daemon to check both idleness and the revision
    /// under its own turn lock. The brain never waits for this RPC.
    fn end_draining(&mut self, session: &str, after: u64) {
        let Some(reports) = self.moved_reports.get_mut(session) else {
            return;
        };
        reports.reading = true;
        let session = session.to_owned();
        let agents = self.agents.clone();
        let tx = self.tx.clone();
        let start = std::thread::Builder::new()
            .name("chief-background-close".into())
            .spawn(move || {
                let result = agents.end_moved_if_idle(&session, after);
                let _ = tx.send(super::Input::DrainingClosed {
                    session,
                    after,
                    result,
                });
            });
        if let Err(e) = start {
            reports.retry();
            (self.log)(&format!("starting conditional session close: {e}"));
        }
    }

    pub(super) fn draining_closed(
        &mut self,
        session: &str,
        after: u64,
        result: Result<bool, String>,
    ) {
        let Some(i) = self
            .draining
            .iter()
            .position(|d| d.session == session && d.after == after)
        else {
            return;
        };
        match result {
            Ok(true) => {
                self.draining.remove(i);
                self.moved_reports.remove(session);
            }
            result => {
                let Some(reports) = self.moved_reports.get_mut(session) else {
                    return;
                };
                if let Err(e) = result {
                    if reports.failures == 0 {
                        (self.log)(&format!("closing moved session {session}: {e}"));
                    }
                    if e == "conditional session close unavailable" {
                        // Older hosts may still report. Recheck on the
                        // next event or connection, not on a hot timer.
                        reports.reading = false;
                        reports.again = false;
                        return;
                    }
                }
                reports.retry();
            }
        }
    }

    fn post_background(
        &mut self,
        session: &str,
        after: u64,
        conversation: Option<String>,
        fold: &TurnFold,
    ) {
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
