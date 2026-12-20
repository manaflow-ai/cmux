//! Subagents and background work (section 9): acpmux sessions tagged
//! `mux.parent=optchat-chief` (mux/host's tag, with this Chief's value) are
//! the Chief's children. When one ends a turn, its final reply becomes one
//! `user` entry `[<child name>] <report>`, which starts a new turn when the
//! Chief is idle; the Chief never waits or polls for it.
//!
//! Deviation: section 9 delivers one message per spawn (all of a spawn's
//! subagents together) and gives subagents the view. Here each child reports
//! on its own, and a child is a plain acpmux agent started with its task.
//! A report is logged whole, like any user message (section 4.2: never cut
//! the compactor's input; CAP is for tool results only).

use cmux_chief::acp::{AcpmuxEvent, SessionStatus, SessionSummary, TurnFolder, TurnOutput};
use cmux_chief::rules::{PARENT_TAG, turn_ended};
use serde_json::Value;

use super::{Brain, Source};
use crate::acpmux::AgentEvent;
use crate::state::{ChildRecord, ChildStatus};

pub(super) const NO_REPLY_TEXT: &str = "(no reply text)";

fn busy(status: SessionStatus) -> bool {
    matches!(status, SessionStatus::Running | SessionStatus::Waiting)
}

impl Brain {
    /// A reconnect list or change can be the last record of the exact
    /// profile. Save it before reconciliation can retire the session.
    fn observe_orphan_profile(&mut self, session: &SessionSummary, listed: bool) -> bool {
        let id = &session.session_id;
        // A replacement watch can be up before the old worker
        // dispatches TurnEnded and makes its active turn an orphan.
        if !self.is_turn_session(id)
            && !self
                .state
                .orphans
                .iter()
                .any(|o| !o.owner_stopped && o.session == *id)
        {
            return true;
        }
        if let Err(e) = crate::turn::observe_profile(
            &self.chat,
            &mut self.orphan_profile_revisions,
            session,
            listed,
        ) {
            self.fatal = Some(format!("recording the adopted turn profile: {e}"));
            return false;
        }
        true
    }

    pub(super) fn on_agents(&mut self, event: AgentEvent) {
        match event {
            AgentEvent::Up(sessions) => {
                if (self.state.turn.is_some() || !self.state.orphans.is_empty())
                    && sessions
                        .iter()
                        .any(|s| !self.observe_orphan_profile(s, true))
                {
                    return;
                }
                if self.phase == super::Phase::Running {
                    self.reconnected_during_turn = true;
                    if let Some(turn) = &self.state.turn {
                        self.review_turn_asks(&turn.key, true);
                    }
                }
                // Repeated discovery on the same link must not answer a
                // pending permission twice. A real outage invalidates
                // all observations, including an unconfirmed response.
                if !self.agents_up {
                    self.adopted_tools.clear();
                }
                self.agents_up = true;
                self.idle_misses.clear();
                self.stopped_busy.clear();
                self.reap_closed_compactor_sessions(&sessions);
                self.reap_idle_turn_sessions(&sessions);
                self.reconcile_spawns(&sessions);
                // Every saved pending request, even on a previously completed
                // run, must still have its acpmux session after a reconnect.
                let missing: Vec<String> = self
                    .state
                    .spawns
                    .values()
                    .flat_map(|r| &r.subs)
                    .filter(|s| {
                        s.peer.is_none()
                            && s.permission.is_some()
                            // Its session is on another daemon of the home:
                            // its request still waits there.
                            && s.daemon.as_deref().is_none_or(|d| self.is_this_daemon(d))
                            && !sessions
                                .iter()
                                .any(|session| Some(&session.session_id) == s.session_id.as_ref())
                    })
                    .map(|s| s.id.clone())
                    .collect();
                for id in &missing {
                    self.cancel_home_approval(id);
                    if let Some(sub) = self.state.sub_mut(id) {
                        sub.permission = None;
                    }
                }
                if !missing.is_empty() {
                    // Persist the cleared request and deliver its terminal card now.
                    self.save();
                    self.flush_outbox();
                }
                self.reconcile_home_approvals();
                // Restore the watchdog for every hidden pending request with
                // no Allow button: a delivered Home card or a workspace waits.
                let pending: Vec<String> = self
                    .state
                    .spawns
                    .values()
                    .flat_map(|r| &r.subs)
                    .filter(|s| s.permission.is_some())
                    .map(|s| s.id.clone())
                    .collect();
                for id in pending {
                    self.rewatch_permission(&id);
                }
                let sessions_listed: Vec<String> =
                    sessions.iter().map(|s| s.name.clone()).collect();
                // Only the Chief's own children: the compactor and turn
                // sessions come and go by the thousand.
                self.sessions = sessions
                    .into_iter()
                    .filter(|s| self.is_child(s))
                    .map(|s| (s.session_id.clone(), s))
                    .collect();
                for name in std::mem::take(&mut self.stale_sessions) {
                    if let Ok(Some(id)) = self.agents.find(&name) {
                        let _ = self.agents.end_session(&id);
                    }
                }
                self.ensure_chief_inbox(&sessions_listed);
                self.adopt_orphans(false);
                self.catch_up_background();
                self.reconcile_children();
                self.maybe_start_turn();
                self.prewarm_next_turn();
            }
            AgentEvent::Down => {
                self.agents_up = false;
                self.orphan_wait = None;
                self.orphan_profile_revisions.clear();
                self.connection_generation = self.connection_generation.wrapping_add(1);
                self.denial_checks.clear();
                self.turn_asks.clear();
                self.held_turn_asks.clear();
            }
            AgentEvent::Ended => self.daemon_ended(),
            AgentEvent::SessionChanged(session) => self.on_session(session),
            AgentEvent::MovedProcessEnded(session) => {
                if let Some(r) = self.state.moved_reports.get(&session) {
                    self.check_moved(&session, r.after);
                }
            }
            AgentEvent::BackgroundTurn {
                session_id,
                state,
                seq,
                origin,
            } => self.on_background_turn(&session_id, &state, seq, origin),
            AgentEvent::Permission {
                session_id,
                seq,
                permission_id,
                request,
            } => {
                // A live permission names a session, not its prompt.
                // During adoption only the journal establishes ownership,
                // including the gap before the second admission receipt.
                if self.state.orphans.iter().any(|o| o.session == session_id)
                    && (self.state.pending_reuse.contains_key(&session_id)
                        || self.state.earlier_work.contains_key(&session_id)
                        || self
                            .state
                            .moved_reports
                            .get(&session_id)
                            .is_some_and(|r| r.earlier.is_some()))
                {
                    self.adopt_orphans(false);
                    return;
                }
                if (self.state.earlier_work.contains_key(&session_id)
                    || self.state.pending_reuse.contains_key(&session_id))
                    && self
                        .state
                        .turn
                        .as_ref()
                        .is_some_and(|t| t.session_id.as_deref() == Some(session_id.as_str()))
                {
                    let key = (session_id, permission_id);
                    if seq > 0
                        && self
                            .held_turn_asks
                            .get(&key)
                            .is_none_or(|(old, _)| *old < seq)
                    {
                        self.held_turn_asks.insert(key, (seq, request));
                        self.interrupt.review_live_ask();
                    }
                    return;
                }
                if self.is_turn_session(&session_id) {
                    if !self.new_turn_ask(&session_id, &permission_id, seq) {
                        return;
                    }
                    self.turn_permission(session_id, permission_id, request);
                    return;
                }
                if self.sub_permission(&session_id, &permission_id, &request) {
                    return;
                }
                if self.follows(&session_id) {
                    // Permission events carry no prompt id. Replay the same
                    // journal boundary as the report before answering one.
                    if let Some(r) = self.state.moved_reports.get(&session_id) {
                        self.check_moved(&session_id, r.after);
                        return;
                    }
                    if let Some(k) = self.kept.as_ref().filter(|k| k.kept.session == session_id)
                        && !self.owns_parked_event(&session_id, seq, Some(k.kept.after))
                    {
                        return;
                    }
                    self.refuse_missed_asks(&session_id, vec![(permission_id, seq, request)]);
                    return;
                }
                // A child can ask before its session_changed reached us.
                let known = self.sessions.get(&session_id).cloned();
                let session = match known {
                    Some(s) => s,
                    None => match self.agents.session(&session_id) {
                        Ok(Some(s)) => {
                            if self.is_child(&s) {
                                self.sessions.insert(s.session_id.clone(), s.clone());
                            }
                            s
                        }
                        Ok(None) => return,
                        Err(e) => {
                            (self.log)(&format!(
                                "permission request from unknown session {session_id}: {e}"
                            ));
                            return;
                        }
                    },
                };
                let ask = session
                    .tags
                    .get(crate::approval::POLICY_TAG)
                    .map(String::as_str)
                    == Some(crate::approval::ASK);
                if self.is_child(&session) && ask {
                    // Spawned under the spawn floor: refused at once.
                    self.child_permission(&session, permission_id, request);
                } else if self.is_child(&session) {
                    let text = permission_text(&session.name, &request);
                    self.queue(text, Source::Note);
                    // A child has no tab in the person's app, so nobody
                    // can allow it: denied once overdue, unless the Chief
                    // answers or steers it first.
                    self.watch_unanswered(
                        crate::approval::Pending {
                            session_id: session.session_id.clone(),
                            permission_id,
                            tool: crate::approval::tool_name(&request),
                            request,
                            child: Some(session.name.clone()),
                        },
                        "a child agent has no approval button in the app",
                    );
                } else if self.is_own_turn_session(&session) {
                    if !self.owns_parked_event(&session_id, seq, None)
                        || !self.new_turn_ask(&session_id, &permission_id, seq)
                    {
                        return;
                    }
                    // A turn session of this Chief that is not the running
                    // turn (a kept, adopted or ended one): nobody sees its
                    // request, so it is refused at once.
                    let pending = crate::approval::Pending {
                        session_id: session.session_id.clone(),
                        permission_id,
                        tool: crate::approval::tool_name(&request),
                        request,
                        child: None,
                    };
                    (self.log)(&format!(
                        "turn session {} that no turn runs on asked for {}: refusing it",
                        pending.session_id, pending.tool
                    ));
                    self.refuse_by(&pending, "no approver");
                }
            }
        }
    }

    /// Ends this Chief's compactor sessions that acpmux lists as closed.
    /// The compactor purges each node's session when the node is built, so
    /// a closed one is a leftover: an acpmux that saved a purged session's
    /// record again (a late generated title) loaded about 450 of them back
    /// after a restart (2026-10-20). Never a live one, a turn session or
    /// another Chief's.
    fn reap_closed_compactor_sessions(&self, sessions: &[SessionSummary]) {
        let leftovers: Vec<&SessionSummary> = sessions
            .iter()
            .filter(|s| {
                s.status == SessionStatus::Closed
                    && s.tags.get(crate::acpmux::CHIEF_TAG) == Some(&self.settings.chief_id)
                    && s.tags
                        .get(crate::acpmux::CHIEF_ROLE_TAG)
                        .map(String::as_str)
                        == Some(crate::acpmux::COMPACTOR_ROLE)
            })
            .collect();
        if leftovers.is_empty() {
            return;
        }
        let mut failed = 0;
        for s in &leftovers {
            if self.agents.end_session(&s.session_id).is_err() {
                failed += 1;
            }
        }
        (self.log)(&format!(
            "ended {} closed compactor session(s) a stopped host or an older acpmux left{}",
            leftovers.len() - failed,
            if failed > 0 {
                format!(" ({failed} could not be ended)")
            } else {
                String::new()
            }
        ));
    }

    /// Ends this Chief's idle turn sessions that nothing holds: not the
    /// running turn's, not the kept one, not an orphan waiting to be folded
    /// and not one draining work moved to the background. They are what a
    /// stopped host left: an update's handoff drops a kept session the next
    /// host does not take up, and each one stayed listed for good. A lane
    /// host, 2026-12-14: 27 of them sat idle, every one counted against its
    /// session cap while new lanes were placed past it. A busy or closed
    /// session, another Chief's and a compactor's are left alone.
    fn reap_idle_turn_sessions(&self, sessions: &[SessionSummary]) {
        let held: std::collections::BTreeSet<&str> = self
            .state
            .turn
            .as_ref()
            .and_then(|t| t.session_id.as_deref())
            .into_iter()
            .chain(self.state.kept_session.as_deref())
            .chain(self.kept.as_ref().map(|k| k.kept.session.as_str()))
            .chain(self.state.orphans.iter().map(|o| o.session.as_str()))
            .chain(self.state.moved_reports.keys().map(String::as_str))
            .collect();
        let leftovers: Vec<&SessionSummary> = sessions
            .iter()
            .filter(|s| {
                s.status == SessionStatus::Idle
                    && self.is_own_turn_session(s)
                    && !held.contains(s.session_id.as_str())
            })
            .collect();
        if leftovers.is_empty() {
            return;
        }
        let mut failed = 0;
        for s in &leftovers {
            if self.agents.end_session(&s.session_id).is_err() {
                failed += 1;
            }
        }
        (self.log)(&format!(
            "ended {} idle turn session(s) no turn holds, left by a stopped host{}",
            leftovers.len() - failed,
            if failed > 0 {
                format!(" ({failed} could not be ended)")
            } else {
                String::new()
            }
        ));
    }

    /// The session's role outlives its lease. A kept session can lose
    /// the floor between the last read and this card. A detached session
    /// can also retain the tag after we correctly yielded to a new prompt.
    /// A kept cursor is an exact boundary, however long the gap.
    /// For detached sessions only inspect a bounded tail. Leave the
    /// decision to the current caller. A kept session alone is not
    /// proof that its latest prompt can use the previous recipient.
    pub(super) fn owns_parked_event(&self, session: &str, seq: u64, kept: Option<u64>) -> bool {
        let after = kept.unwrap_or_else(|| seq.saturating_sub(128));
        let mut boundary = after == 0 || kept.is_some();
        let read = self.agents.visit_event_pages(
            session,
            after,
            Some(std::time::Instant::now() + std::time::Duration::from_secs(1)),
            &|| true,
            &mut |page| {
                for event in page
                    .iter()
                    .filter(|e| e.valid && e.dir == "mux" && e.kind == "turn_started")
                {
                    if seq > 0 && event.seq >= seq {
                        continue;
                    }
                    if let Some(cursor) = kept {
                        if event.seq > cursor {
                            boundary = false;
                        }
                    } else {
                        boundary = event
                            .msg
                            .get("promptId")
                            .and_then(Value::as_str)
                            .and_then(|id| id.strip_prefix("optchat:"))
                            .is_some_and(|id| id.parse::<u64>().is_ok());
                    }
                }
            },
        );
        read.is_ok() && boundary
    }

    /// A turn session of this Chief (`cmux.chief=<id>`, role `turn`).
    fn is_own_turn_session(&self, session: &SessionSummary) -> bool {
        session.tags.get(crate::acpmux::CHIEF_TAG) == Some(&self.settings.chief_id)
            && session
                .tags
                .get(crate::acpmux::CHIEF_ROLE_TAG)
                .map(String::as_str)
                == Some("turn")
    }

    /// One of the Chief's `chief agents` children; a subagent (section 9,
    /// `optchat.subagent`) is not: its spawn reports for it.
    fn is_child(&self, session: &SessionSummary) -> bool {
        session.tags.get(PARENT_TAG).map(String::as_str) == Some(self.settings.parent.as_str())
            && !session.tags.contains_key(crate::subagents::SUBAGENT_TAG)
    }

    pub(super) fn review_turn_asks(&self, key: &str, reconnect: bool) {
        let key = key.to_owned();
        let connection = self.connection_generation;
        let tx = self.tx.clone();
        self.interrupt.review_asks(
            std::sync::Arc::new(move |session, fold, through, only_live| {
                let asks: Vec<_> = fold
                    .open_asks()
                    .into_iter()
                    .filter(|(_, seq, _)| *seq <= through)
                    .collect();
                if !asks.is_empty() || reconnect || only_live {
                    let _ = tx.send(super::Input::RecoveredAsks {
                        only_live,
                        through,
                        key: key.clone(),
                        session: session.to_owned(),
                        connection,
                        asks,
                    });
                }
            }),
            reconnect,
        );
    }

    fn on_session(&mut self, session: SessionSummary) {
        if !self.observe_orphan_profile(&session, false) {
            return;
        }
        if session.pending_permissions == 0 {
            // Answered (by the person's app, or a deny): nothing to watch.
            self.forget_unanswered_of(&session.session_id);
        } else if self.is_turn_session(&session.session_id) {
            // The summary may be the only surviving signal of an ask.
            self.interrupt.wake_reader();
        }
        // The session/cancel acknowledgement can predate a live child.
        // A new busy notification while the first page is still pending
        // must reach it now. Repeated activity cannot reset a slow read.
        if !busy(session.status) {
            self.stopped_busy.remove(&session.session_id);
        } else if self.agents_up
            && self
                .state
                .orphans
                .iter()
                .any(|o| o.owner_stopped && o.session == session.session_id)
            && self.stopped_busy.insert(session.session_id.clone())
        {
            self.agents.rearm_recovery_stop(&session.session_id);
            self.adopt_orphans(false);
            self.maybe_start_turn();
            return;
        }
        // A previously idle receipt may have progressed (e.g. a
        // background turn started). Re-evaluate before accepting work.
        if self.agents_up && self.idle_misses.remove(&session.session_id).is_some() {
            self.adopt_orphans(false);
            self.maybe_start_turn();
            return;
        }
        // Reconcile the end of an adopted turn or a missed permission
        // request. The resume takes precedence over later messages.
        if self.agents_up
            && self.orphan_wait.is_some()
            && (session.status != SessionStatus::Running || session.pending_permissions > 0)
            && self
                .state
                .orphans
                .iter()
                .any(|o| o.session == session.session_id)
        {
            self.adopt_orphans(false);
            if self.orphan_wait.is_none() {
                self.maybe_start_turn();
            }
            return;
        }
        if session.pending_permissions > 0
            && !self.is_turn_session(&session.session_id)
            && self.follows(&session.session_id)
        {
            // A waiting report cannot produce a bracket end until its
            // request is answered. A summary alone must wake the reader.
            self.read_background(&session.session_id);
            return;
        }
        if self.sub_changed(&session) {
            return;
        }
        if !self.is_child(&session) {
            self.sessions.remove(&session.session_id);
            return;
        }
        let before = self
            .sessions
            .insert(session.session_id.clone(), session.clone())
            .map(|s| s.status);
        let id = session.session_id.clone();
        let record = self
            .state
            .children
            .entry(id.clone())
            .or_insert_with(|| ChildRecord {
                name: session.name.clone(),
                status: if busy(session.status) {
                    ChildStatus::Running
                } else {
                    ChildStatus::Reported
                },
                floor: 0,
            });
        let was = record.status;
        if turn_ended(before, session.status) && was == ChildStatus::Running {
            self.child_finished(&session);
        } else if busy(session.status) {
            record.status = ChildStatus::Running;
        } else if matches!(
            session.status,
            SessionStatus::Closed | SessionStatus::Disconnected
        ) && was == ChildStatus::Running
        {
            record.status = ChildStatus::Reported;
            let text = format!(
                "[{}] (stopped without a report: its session is {:?})",
                session.name, session.status
            );
            self.queue(text, Source::Note);
        }
        if self.state.children.get(&id).map(|r| r.status) != Some(was) || before.is_none() {
            self.save();
        }
    }

    /// Turn sessions whose connection was lost: fold what they did since into
    /// the log, then remove them. One that cannot be read stays for the next
    /// connect, unless acpmux no longer knows it (a daemon restart purged it):
    /// then nothing more can be read and it is dropped.
    ///
    /// One that still runs (its harness lives in an agent host the next
    /// daemon adopted after an update; user 2026-10-20 "updates must never
    /// cut Chief") is left running: ending it would lose its work and the
    /// resume turn would do it again. A new owner message or the wait
    /// deadline can replace a text reply. A command must first finish.
    pub(super) fn adopt_orphans(&mut self, force: bool) {
        self.adopt_in_order(force, None);
    }

    pub(super) fn adopt_after_stop(&mut self, session: &str) {
        self.adopt_in_order(false, Some(session));
    }

    fn adopt_in_order(&mut self, force: bool, first: Option<&str>) {
        self.orphan_retry = None;
        let previously_active = self.adopted_turn.take();
        let mut prior_tools = std::mem::take(&mut self.adopted_tools);
        if self.state.orphans.is_empty() {
            self.orphan_wait = None;
            return;
        }
        // Message inserts latch a write failure until the store
        // reopens. The pending session is already on disk. Retrying
        // adoption here would block every following message forever.
        if let Some(error) = self.chat.status().fatal {
            self.fatal = Some(format!("the memory stopped writing: {error}"));
            return;
        }
        // A correction queued during the link outage has the same
        // priority as one received after adoption.
        let force = force
            || self.force_orphan_read
            || self.queue.iter().any(super::Queued::is_owner_message);
        self.force_orphan_read = false;
        let mut orphans = std::mem::take(&mut self.state.orphans);
        let latest = orphans
            .iter()
            .rev()
            .find(|o| self.state.orphan_replies.contains_key(&o.session))
            .map(|o| o.session.clone());
        // A Stop should never queue behind cleanup RPCs for another
        // session. Restore chronology before committing the survivors.
        let order = first.map(|selected| {
            let order = orphans
                .iter()
                .enumerate()
                .map(|(i, o)| (o.session.clone(), i))
                .collect::<std::collections::HashMap<_, _>>();
            orphans.sort_by_key(|o| o.session != selected);
            order
        });
        let mut failed_reply = false;
        let mut gone = Vec::new();
        let mut running = false;
        let mut follow = Vec::new();
        for orphan in orphans {
            let mut unverified = self.state.unverified_inbox_session.as_deref()
                == Some(&orphan.session)
                || self
                    .state
                    .unverified_relay_sessions
                    .contains(&orphan.session);
            let mut prior = prior_tools.remove(&orphan.session);
            let mut pending = false;
            let status = if unverified || orphan.owner_stopped {
                Ok(None)
            } else {
                self.agents.recovery_session(&orphan.session).and_then(|s| {
                    let Some(s) = s else {
                        return Ok(None);
                    };
                    if let Some(check) = self.state.legacy_relay_check.as_ref()
                        && check.session == orphan.session
                    {
                        unverified = self.legacy_relay_matches(&s, &check.clone())?;
                        self.state.legacy_relay_check = None;
                        if unverified {
                            self.state
                                .unverified_relay_sessions
                                .insert(orphan.session.clone());
                            return Ok(None);
                        }
                    }
                    if !s.harness.is_empty() {
                        self.orphan_profile_revisions.remove(&orphan.session);
                    }
                    crate::turn::observe_profile(
                        &self.chat,
                        &mut self.orphan_profile_revisions,
                        &s,
                        false,
                    )?;
                    pending = s.pending_permissions > 0 || s.status == SessionStatus::Waiting;
                    if let Some(seq) = s.last_seq
                        && prior.as_ref().is_some_and(|fold| fold.seq() > seq)
                    {
                        prior = None;
                    }
                    Ok(Some(s.status))
                })
            };
            let idle_session = matches!(
                status,
                Ok(Some(
                    SessionStatus::Idle | SessionStatus::Ready | SessionStatus::Closed
                ))
            );
            let current_conversation = self
                .state
                .orphan_conversations
                .get(&orphan.session)
                .is_none_or(|c| Some(c) == self.state.conversation.as_ref());
            let was_active =
                previously_active.as_ref() == Some(&orphan.session) && !orphan.owner_stopped;
            let idle = idle_session
                && self.state.resumes.is_empty()
                && !self.state.moved_reports.contains_key(&orphan.session);
            let misses = self.idle_misses.remove(&orphan.session).unwrap_or(0);
            let observed = status.as_ref().ok().copied().flatten();
            let was_running = observed.is_some_and(busy);
            // The session can stay Running for an earlier background
            // agent after our own prompt has ended. Verify its exact
            // journal boundary without requesting an interruption.
            let queued = self.state.pending_reuse.get(&orphan.session).cloned();
            // A worker can lose the pending answer after its old reader
            // has already been handed off. That boundary still owns Stop.
            let saved_scope = self
                .state
                .earlier_work
                .get(&orphan.session)
                .or_else(|| {
                    self.state
                        .moved_reports
                        .get(&orphan.session)?
                        .earlier
                        .as_ref()
                })
                .map(|s| (s.admitted_at, s.prompt.clone()));
            let earlier = saved_scope.as_ref().map(|s| s.0);
            let passive = !force && was_running && (queued.is_some() || earlier.is_some());
            let stopped_scope =
                !unverified && orphan.owner_stopped && (queued.is_some() || earlier.is_some());
            let still_runs = match status {
                Ok(s) if pending || passive || (s.is_some_and(busy) && force) || stopped_scope => {
                    let fold = prior.get_or_insert_with(Default::default);
                    let scoped = queued.is_some() || earlier.is_some();
                    crate::turn::busy_tool(&*self.agents, &orphan.session, fold, scoped).map(
                        |working| {
                            let ours = fold.probed_prompt.as_ref().is_some_and(|(seq, id)| {
                                queued
                                    .as_ref()
                                    .is_some_and(|(key, after)| key == id && seq > after)
                                    || earlier == Some(*seq)
                            });
                            let complete = fold.ended().is_some() && ours;
                            if stopped_scope {
                                // The daemon refuses an exact Stop while an ask
                                // is open. Only the proven owner may decline it.
                                if ours && !fold.scope.closed {
                                    self.refuse_missed_asks(&orphan.session, fold.open_asks());
                                }
                                return false;
                            }
                            let changed = fold.probed_prompt.as_ref().is_some_and(|(seq, id)| {
                                earlier.is_some_and(|admitted| *seq > admitted)
                                    || queued
                                        .as_ref()
                                        .is_some_and(|(key, after)| seq > after && key != id)
                            });
                            if changed {
                                // Neither the next agent’s permission nor its
                                // running command should block our correction.
                                // Admission and the bounded replay verify the
                                // boundary again before releasing the orphan.
                                return !force && !fold.scope.closed;
                            }
                            if pending && (!scoped || (ours && !fold.scope.closed)) {
                                self.refuse_missed_asks(&orphan.session, fold.open_asks());
                            }
                            (pending && !complete) || working || (passive && !complete)
                        },
                    )
                }
                result => result.map(|s| s.is_some_and(busy)),
            }
            .unwrap_or_else(|e| {
                // Reading an approval must not postpone an exact Stop.
                if stopped_scope {
                    return false;
                }
                if e == crate::acpmux::READING {
                    self.force_orphan_read |= force;
                } else {
                    (self.log)(&format!("checking adopted session {}: {e}", orphan.session));
                }
                self.orphan_retry =
                    Some(std::time::Instant::now() + std::time::Duration::from_secs(2));
                true
            });
            if still_runs {
                if let Some(previous) = prior {
                    // The probe never commits transcript entries. A restart
                    // must still remember a command seen only by this reader,
                    // including on a page before a failed successor.
                    if let Some(before) = previous.active_after() {
                        let key = crate::state::observed_work_key(&orphan.session);
                        let seq = before.saturating_add(1);
                        let saved = self.chat.state(&key).ok().flatten();
                        if seq > crate::state::folded(&self.chat, &orphan.session)
                            && saved
                                .and_then(|v| v.parse::<u64>().ok())
                                .is_none_or(|n| n < seq)
                            && let Err(error) = self.chat.put_state(&[(key, Some(seq.to_string()))])
                        {
                            self.fatal = Some(format!("saving the adopted command: {error}"));
                        }
                    }
                    self.adopted_tools.insert(orphan.session.clone(), previous);
                }
                (self.log)(&format!(
                    "orphan turn session {} still runs (the next acpmux adopted it); no turn starts until it ends",
                    orphan.session
                ));
                running = true;
                // Tool completion need not change Running to Idle.
                // A queued correction should yield at the next text,
                // not wait for the whole reply or the orphan deadline.
                if force || pending || passive {
                    self.orphan_retry =
                        Some(std::time::Instant::now() + std::time::Duration::from_secs(2));
                }
                if current_conversation {
                    self.adopted_turn = Some(orphan.session.clone());
                }
                self.state.orphans.push(orphan);
                continue;
            }
            let existing = self
                .state
                .moved_reports
                .get(&orphan.session)
                .map(|r| r.after);
            // Retire only the misclassified session, keeping its
            // journal until the recovery cursor reaches the last page.
            let stop = if unverified {
                self.agents.stop_preserving_history(&orphan.session)
            } else {
                Ok(())
            };
            let admission = if !unverified
                && let Some((prompt, after)) = self.state.pending_reuse.get(&orphan.session)
            {
                crate::turn::pending_admission(
                    &*self.agents,
                    &orphan.session,
                    prompt,
                    *after,
                    existing,
                    orphan.owner_stopped,
                )
            } else {
                Ok((None, None))
            };
            let admitted_at = admission
                .as_ref()
                .ok()
                .and_then(|(_, at)| at.as_ref().map(|v| v.admitted_at))
                // Progress can commit the new prompt before a crash.
                // Its receipt retires the pending prompt, while a moved
                // command still needs the older process cursor.
                .or(earlier);
            let mut from_journal = None;
            let adoption = match (stop, admission) {
                (Err(e), _) if !e.contains("no session matches") => Err((e, None)),
                (_, Err(e)) if !orphan.owner_stopped => Err((e, None)),
                (_, Err(e)) => Ok(crate::turn::Adoption::Stopping(e)),
                (_, Ok((Some(result), earlier))) => {
                    from_journal = earlier;
                    Ok(result)
                }
                (_, Ok((None, earlier))) => {
                    from_journal = earlier;
                    crate::turn::adopt_with_reports(
                        &*self.agents,
                        &self.chat,
                        &orphan,
                        crate::turn::Replay {
                            passive,
                            prompt: self
                                .state
                                .pending_reuse
                                .get(&orphan.session)
                                .map(|(id, _)| id.as_str())
                                .or_else(|| saved_scope.as_ref().map(|(_, id)| id.as_str())),
                            following: existing,
                            admitted_at,
                        },
                        if unverified {
                            Some(SessionStatus::Closed)
                        } else {
                            observed
                        },
                        &mut self.orphan_profile_revisions,
                        &*self.log,
                    )
                }
            };
            if !unverified
                && !orphan.owner_stopped
                // An incomplete page or failed harness lookup leaves the
                // result staged until the next successful recovery pass.
                && matches!(&adoption, Ok(crate::turn::Adoption::Done(_) | crate::turn::Adoption::Deferred))
                && (self.state.orphan_replies.contains_key(&orphan.session)
                    || self
                        .state
                        .resumes
                        .iter()
                        .any(|r| r.from_session.as_ref() == Some(&orphan.session)))
            {
                let key = crate::state::pi_failed_key(&orphan.session);
                match self.chat.state(&key) {
                    Ok(Some(diagnostic)) => {
                        // The terminal page can commit immediately before
                        // host replacement, or arrive during adoption.
                        failed_reply |= self.finish_pi_result(
                            &orphan.session,
                            current_conversation && latest.as_ref() == Some(&orphan.session),
                            &diagnostic,
                        );
                        gone.push((key, None));
                    }
                    Err(error) => {
                        self.fatal = Some(format!("reading interrupted turn result: {error}"));
                        self.state.orphans.push(orphan);
                        continue;
                    }
                    Ok(None) => {}
                }
            }
            match adoption {
                Ok(crate::turn::Adoption::Stopping(error)) => {
                    (self.log)(&format!("unconfirmed Stop for {}: {error}", orphan.session));
                    if current_conversation {
                        running = true;
                        self.adopted_turn = Some(orphan.session.clone());
                    }
                    self.orphan_retry =
                        Some(std::time::Instant::now() + std::time::Duration::from_secs(2));
                    self.state.orphans.push(orphan);
                }
                Ok(crate::turn::Adoption::Running) => {
                    running = true;
                    if current_conversation {
                        self.adopted_turn = Some(orphan.session.clone());
                    }
                    // A revision can advance without another status change.
                    self.orphan_retry =
                        Some(std::time::Instant::now() + std::time::Duration::from_secs(2));
                    self.state.orphans.push(orphan);
                }
                Ok(crate::turn::Adoption::Done(cursor)) => {
                    let queued = self.state.pending_reuse.remove(&orphan.session).is_some();
                    let saved_earlier = self.state.earlier_work.remove(&orphan.session);
                    self.stopped_busy.remove(&orphan.session);
                    let reply = self.state.orphan_replies.remove(&orphan.session);
                    let conversation = self.state.orphan_conversations.remove(&orphan.session);
                    if let Some(cursor) = cursor {
                        let after = cursor.after;
                        let reports = self
                            .state
                            .moved_reports
                            .entry(orphan.session.clone())
                            .or_insert_with(|| super::MovedReports::new(after, conversation));
                        // The first receipt persists the old reader, the
                        // second normally transfers ownership. Reconstruct
                        // that boundary when the process died between them.
                        if let Some(mut earlier) = from_journal {
                            earlier.answers = std::mem::take(&mut reports.report_route.answers);
                            reports.earlier = Some(earlier);
                            if let Some(reply) = reply {
                                reports.report_route.answers = reply.answers;
                            }
                        } else if !queued
                            && reports.report_route.answers.is_empty()
                            && let Some(reply) = reply
                        {
                            reports.report_route.answers = reply.answers;
                        }
                        if saved_earlier.is_some() {
                            reports.earlier = saved_earlier;
                        } else if let Some((through, tools)) = cursor.queued {
                            reports.pre_admission(through, tools);
                        }
                        reports.after = reports.after.min(after);
                        reports.drain_idle |= cursor.ordinary;
                        follow.push((orphan.session.clone(), reports.after));
                        gone.extend(crate::state::hand_off_fold(&orphan.session));
                    } else {
                        gone.extend(crate::state::forget_fold(&orphan.session));
                        self.state.moved_reports.remove(&orphan.session);
                    }
                    (self.log)(&format!("folded orphan turn session {}", orphan.session))
                }
                // On an old daemon, an idle turn whose history was
                // fully committed needs only cleanup. Keep it protected
                // from the reaper until a later capable link can close
                // it, without blocking the resume or polling forever.
                Ok(crate::turn::Adoption::Deferred) if idle_session || orphan.owner_stopped => {
                    self.idle_misses.insert(orphan.session.clone(), 2);
                    self.state.orphan_replies.remove(&orphan.session);
                    self.state.orphans.push(orphan);
                }
                Ok(crate::turn::Adoption::Deferred) => {
                    if current_conversation && (was_running || was_active) {
                        running = true;
                        self.adopted_turn = Some(orphan.session.clone());
                    }
                    self.orphan_retry =
                        Some(std::time::Instant::now() + std::time::Duration::from_secs(2));
                    self.state.orphans.push(orphan);
                }
                Err((e, stop_status)) => {
                    let reading = e == crate::acpmux::READING;
                    if reading {
                        self.force_orphan_read |= force;
                        // Reading a later journal page can span dispatches.
                        // Resume the probe as well as the transcript fold.
                        if let Some(previous) = prior {
                            self.adopted_tools.insert(orphan.session.clone(), previous);
                        }
                    } else {
                        (self.log)(&format!("orphan turn session {}: {e}", orphan.session));
                    }
                    // Pending RPC slices aren't failures. A confirmed Stop
                    // followed by a closed/idle session can release Home
                    // after real read failures without purging the journal.
                    let idle = idle
                        || matches!(
                            stop_status,
                            Some(
                                SessionStatus::Idle | SessionStatus::Ready | SessionStatus::Closed
                            )
                        );
                    // An unavailable receipt on an idle daemon should
                    // not lock up Home or cause a perpetual polling loop.
                    // Keep it on disk and retry on a session change or
                    // reconnect. A running command, a pending resume or
                    // an unconfirmed Stop still blocks replacement.
                    // Keep Stop aimed at a live session through an
                    // unreadable page or an unavailable close guard.
                    // Ready or Idle can precede adoption of a live
                    // host. An unreadable journal cannot disprove a
                    // command already observed on the previous link.
                    let active_command = stop_status.or(observed) != Some(SessionStatus::Closed)
                        && (crate::state::uncommitted_work(&self.chat, &orphan.session)
                            || [
                                crate::state::active_key(&orphan.session),
                                crate::state::terminal_key(&orphan.session),
                            ]
                            .iter()
                            .any(|key| !matches!(self.chat.state(key), Ok(None))));
                    let preserve = was_running || was_active || active_command;
                    if preserve && current_conversation {
                        running = true;
                        self.adopted_turn = Some(orphan.session.clone());
                    }
                    if reading && misses > 0 && !preserve {
                        // Polling a still-open request is neither a
                        // successful read nor a new failed attempt.
                        self.idle_misses.insert(orphan.session.clone(), misses);
                    } else if idle && !preserve && !reading {
                        self.idle_misses
                            .insert(orphan.session.clone(), misses.saturating_add(1));
                    }
                    if reading || preserve || !idle || misses == 0 {
                        self.orphan_retry =
                            Some(std::time::Instant::now() + std::time::Duration::from_secs(2));
                    }
                    self.state.orphans.push(orphan);
                }
            }
        }
        if let Some(order) = order {
            self.state
                .orphans
                .sort_by_key(|o| order.get(&o.session).copied());
        }
        if self
            .state
            .unverified_inbox_session
            .as_ref()
            .is_some_and(|session| {
                !self
                    .state
                    .orphans
                    .iter()
                    .any(|orphan| &orphan.session == session)
            })
        {
            self.state.unverified_inbox_session = None;
        }
        self.state.retain_relay_checks();
        self.orphan_profile_revisions.retain(|id, _| {
            self.state.orphans.iter().any(|o| &o.session == id)
                || self.state.turn.as_ref().and_then(|t| t.session_id.as_ref()) == Some(id)
        });
        self.orphan_wait = match (running, self.orphan_wait) {
            (false, _) => None,
            (true, Some(at)) if at > std::time::Instant::now() => Some(at),
            (true, _) => Some(std::time::Instant::now() + super::ORPHAN_WAIT),
        };
        self.save_with(gone);
        if failed_reply {
            self.flush_outbox();
        }
        for (session, after) in follow {
            self.check_moved(&session, after);
        }
        // Adoption can itself encounter a fatal write failure. Save
        // the remaining sessions before asking the host to reopen.
        if let Some(error) = self.chat.status().fatal {
            self.fatal = Some(format!("the memory stopped writing: {error}"));
        }
    }

    /// After a reconnect: children whose turn ended while the host was away,
    /// children that vanished, and permission requests still pending.
    fn reconcile_children(&mut self) {
        let mut finished = Vec::new();
        let mut gone = Vec::new();
        for (id, record) in &self.state.children {
            if record.status != ChildStatus::Running {
                continue;
            }
            match self.sessions.get(id) {
                Some(s) if matches!(s.status, SessionStatus::Ready | SessionStatus::Idle) => {
                    finished.push(s.clone())
                }
                Some(_) => {}
                None => gone.push(id.clone()),
            }
        }
        for id in gone {
            // The Chief may have told the user it is running: say it is gone.
            if let Some(record) = self.state.children.remove(&id) {
                let text = format!(
                    "[{}] (gone: its session no longer exists, so no report will come)",
                    record.name
                );
                self.queue(text, Source::Note);
            }
        }
        for session in finished {
            self.child_finished(&session);
        }
        // Requests raised while the host was away arrive as no notification.
        let asking: Vec<SessionSummary> = self
            .sessions
            .values()
            .filter(|s| self.is_child(s) && s.pending_permissions > 0)
            .cloned()
            .collect();
        for s in asking {
            let text = format!(
                "[{}] has {} pending permission request(s). Nobody can allow them (only the person's cmux app allows, and it has no tab there): deny with `chief agents deny {}`, or tell it what to do instead.",
                s.name, s.pending_permissions, s.name
            );
            self.queue(text, Source::Note);
        }
        // Tagged sessions first seen now: running ones report when they end.
        let unseen: Vec<SessionSummary> = self
            .sessions
            .values()
            .filter(|s| self.is_child(s) && !self.state.children.contains_key(&s.session_id))
            .cloned()
            .collect();
        for s in unseen {
            let status = if busy(s.status) {
                ChildStatus::Running
            } else {
                ChildStatus::Reported
            };
            self.state.children.insert(
                s.session_id.clone(),
                ChildRecord {
                    name: s.name.clone(),
                    status,
                    floor: 0,
                },
            );
        }
        self.save();
    }

    /// Queues the child's report: every turn it ended after its floor, one
    /// `[name] reply` each. A report already queued for this child (it ended
    /// again before the Chief's next turn) is made again from all of its
    /// turns, so no turn's report is lost.
    fn child_finished(&mut self, session: &SessionSummary) {
        let id = &session.session_id;
        let floor = self.state.children.get(id).map_or(0, |r| r.floor);
        let queued = self.queue.iter().position(
            |q| matches!(&q.source, Source::Child { session_id, .. } if session_id == id),
        );
        let (text, next_floor) = match self.agents.events(id, floor) {
            Ok(events) => {
                let (mut replies, last_end, _) = ended_replies(&events);
                if replies.is_empty() {
                    replies.push(NO_REPLY_TEXT.to_owned());
                }
                let text = replies
                    .iter()
                    .map(|r| format!("[{}] {r}", session.name))
                    .collect::<Vec<_>>()
                    .join("\n\n");
                // The floor is the last folded turn end, not the session's
                // last seq: that can already be inside the next turn, whose
                // `turn_started` the next fold would then never see.
                (text, last_end.unwrap_or(floor))
            }
            Err(e) if queued.is_some() => {
                // Keep what is queued; the next turn end reads it again.
                (self.log)(&format!(
                    "child {}: its report could not be read: {e}",
                    session.name
                ));
                return;
            }
            Err(e) => (
                format!("[{}] (its report could not be read: {e})", session.name),
                session.last_seq.unwrap_or(floor),
            ),
        };
        (self.log)(&format!(
            "child {} finished; queued its report",
            session.name
        ));
        let source = Source::Child {
            session_id: id.clone(),
            floor: next_floor,
        };
        match queued {
            Some(k) => {
                self.queue[k] = super::Queued {
                    arrival: self.queue[k].arrival,
                    text,
                    source,
                    images: Vec::new(),
                    conversation: None,
                    logged: false,
                }
            }
            None => self.queue(text, source),
        }
    }
}

/// The final reply of every turn that ended in `events`, oldest first (a
/// failed turn's error included), and the seq of the last turn end. A turn's
/// final reply is its words after its last tool call (the last words it said,
/// when it ended on a tool call): the folder's turn text glues every progress
/// line of the run together with no break, which put whole runs in report
/// bubbles (Leo, 2026-10-31).
pub(super) fn ended_replies(events: &[AcpmuxEvent]) -> (Vec<String>, Option<u64>, bool) {
    let mut folder = TurnFolder::default();
    let mut replies = Vec::new();
    let mut last_end = None;
    let mut cancelled = false;
    // Byte offsets into the running turn's text where its tool calls fell.
    let mut cuts: Vec<usize> = Vec::new();
    for event in events {
        // A turn the user stopped (`session/cancel`) ends with stopReason cancelled.
        let stopped = event.kind == "turn_end"
            && event.msg.get("stopReason").and_then(Value::as_str) == Some("cancelled");
        if is_own_tool_call(event)
            && let Some(turn) = folder.running()
            && cuts.last() != Some(&turn.text.len())
        {
            cuts.push(turn.text.len());
        }
        for output in folder.apply(event) {
            match output {
                TurnOutput::Started { .. } => cuts.clear(),
                // The hold turn of a subagent started before the one-prompt
                // start (goal.rs) only said `ready`: its run went on in the
                // goal turn, so it neither reports nor ends. One that was
                // stopped or failed got no goal turn: it ends.
                TurnOutput::Ended {
                    turn, error: None, ..
                } if !stopped && crate::goal::is_hold_prompt(turn.prompt_id.as_deref()) => {
                    cuts.clear();
                }
                TurnOutput::Ended { turn, seq, error } => {
                    last_end = Some(seq);
                    cancelled = stopped || crate::fold::is_cancelled(error.as_deref());
                    let text = final_words(&turn.text, &cuts);
                    cuts.clear();
                    let reply = match error {
                        Some(error) if text.is_empty() => format!("(turn failed: {error})"),
                        Some(error) => format!("{text}\n\n(turn failed: {error})"),
                        None => text.to_owned(),
                    };
                    if !reply.is_empty() {
                        replies.push(reply);
                    }
                }
                _ => {}
            }
        }
    }
    (replies, last_end, cancelled)
}

/// The goal snapshot of a `session_info_update` (`_meta.goal`; null when
/// cleared), if `event` is one.
fn goal_of(event: &AcpmuxEvent) -> Option<&Value> {
    event.msg.get("params")?.pointer("/update/_meta/goal")
}

/// Whether the session reported a goal in `events` (Codex's own, set from
/// the stop condition: goal.rs).
/// Whether a prompt came after seq `end` in `events` (acpmux logs `user_message` when a prompt
/// is taken, `turn_started` when it runs): the turn that ended at `end` is not the run's end,
/// the next one is. A Chief restart cuts a turn, and the Chief's next prompt can be queued behind
/// it before the reopened session's idle reaches the host.
/// A prompt acpmux refused or took back out of its queue (`prompt_refused`, `queue_removed`)
/// starts no turn, so it does not count.
pub(super) fn prompt_after(events: &[AcpmuxEvent], end: u64) -> bool {
    let id = |e: &AcpmuxEvent| {
        e.msg
            .get("promptId")
            .and_then(Value::as_str)
            .map(str::to_owned)
    };
    let dropped: Vec<String> = events
        .iter()
        .filter(|e| e.dir == "mux" && matches!(e.kind.as_str(), "prompt_refused" | "queue_removed"))
        .filter_map(id)
        .collect();
    events.iter().any(|e| {
        e.seq > end
            && e.dir == "mux"
            && match e.kind.as_str() {
                "turn_started" => true,
                "user_message" => id(e).is_none_or(|p| !dropped.contains(&p)),
                _ => false,
            }
    })
}

/// Whether every prompt in `events` (at least one) was an acpmux notice (`user_message` whose
/// `_meta.provenance.kind` is `notice`: a background command of its own finished, a watch
/// fired), none the Chief's or the person's.
/// acpmux batches notices that arrive together into one `agent_digest` prompt whose messages are
/// each a notice (live, Nov 18: most notices came that way); it counts as a notice too.
pub(super) fn notice_only(events: &[AcpmuxEvent]) -> bool {
    let mut prompts = events
        .iter()
        .filter(|e| e.dir == "mux" && e.kind == "user_message")
        .peekable();
    prompts.peek().is_some() && prompts.all(|e| is_notice(&e.msg))
}

pub(super) fn has_task_prompt(events: &[AcpmuxEvent]) -> bool {
    events
        .iter()
        .any(|event| event.dir == "mux" && event.kind == "user_message" && !is_notice(&event.msg))
}

pub(super) fn is_notice(msg: &serde_json::Map<String, Value>) -> bool {
    let Some(provenance) = msg.get("_meta").and_then(|m| m.get("provenance")) else {
        return false;
    };
    match provenance.get("kind").and_then(Value::as_str) {
        Some("notice") => true,
        Some("agent_digest") => provenance
            .get("messages")
            .and_then(Value::as_array)
            .is_some_and(|m| {
                !m.is_empty()
                    && m.iter().all(|x| {
                        x.pointer("/provenance/kind").and_then(Value::as_str) == Some("notice")
                    })
            }),
        // The inbox's wake for held tool notices (task ends): each of its messages a notice.
        Some("inbox_notice") => {
            let mut messages = inbox_notice_messages(Some(provenance)).peekable();
            messages.peek().is_some()
                && messages.all(|m| m.get("notice").is_some_and(Value::is_object))
        }
        _ => false,
    }
}

/// The most background work a subagent record keeps (a leak never grows it).
const BACKGROUND_KEPT: usize = crate::state::SubRecord::BACKGROUND_KEPT;

/// A subagent's background work still pending after `events`, from `pending` (what was pending
/// before them): the harness's background shells and monitors (acpmux `process_update`, Claude
/// Code and Codex alike: `running` adds its id, any other state removes it) and the daemon's
/// tasks (`bg_start`: a `bg-…` id in its result adds it; its notice, or a `bg_stop` naming it,
/// removes it). Work pending when a run ends will wake the subagent again with a notice
/// (tests/subagent_waiting.rs).
pub(super) fn background_after(pending: &[String], events: &[AcpmuxEvent]) -> Vec<String> {
    let mut out: Vec<String> = pending.to_vec();
    let add = |out: &mut Vec<String>, id: String| {
        if !out.contains(&id) {
            out.push(id);
        }
    };
    for e in events {
        match (e.dir.as_str(), e.kind.as_str()) {
            ("mux", "process_update") => {
                let Some(p) = e.msg.get("process") else {
                    continue;
                };
                let Some(id) = p.get("id").and_then(Value::as_str) else {
                    continue;
                };
                if p.get("state").and_then(Value::as_str) == Some("running") {
                    add(&mut out, id.to_owned());
                } else {
                    out.retain(|x| x != id);
                }
            }
            ("in", "tool_call" | "tool_call_update") => {
                let text = Value::Object(e.msg.clone()).to_string();
                let started = e.kind == "tool_call_update" && text.contains("bg_start");
                let stopped = text.contains("bg_stop");
                if !(started || stopped) {
                    continue;
                }
                for id in bg_ids(&text) {
                    if stopped {
                        out.retain(|x| *x != id);
                    } else {
                        add(&mut out, id);
                    }
                }
            }
            ("mux", "user_message") => {
                for id in notice_task_ids(&e.msg) {
                    out.retain(|x| *x != id);
                }
            }
            _ => {}
        }
    }
    let excess = out.len().saturating_sub(BACKGROUND_KEPT);
    out.drain(..excess);
    out
}

/// The daemon task ids (`bg-` and 12 hex digits) in `text`.
fn bg_ids(text: &str) -> Vec<String> {
    let bytes = text.as_bytes();
    let mut out = Vec::new();
    let mut i = 0;
    while let Some(k) = text[i..].find("bg-") {
        let start = i + k;
        let id = &bytes[start + 3..(start + 15).min(bytes.len())];
        let before = start.checked_sub(1).map(|b| bytes[b]);
        let after = bytes.get(start + 15).copied();
        let word = |c: Option<u8>| c.is_some_and(|c| c.is_ascii_alphanumeric() || c == b'-');
        if id.len() == 12 && id.iter().all(u8::is_ascii_hexdigit) && !word(before) && !word(after) {
            let id = text[start..start + 15].to_owned();
            if !out.contains(&id) {
                out.push(id);
            }
        }
        i = start + 3;
    }
    out
}

/// The daemon tasks a notice prompt says ended: `bgTaskId` of the notice, or of each notice in
/// a digest, and the `bg-done-<id>` prompt ids.
fn notice_task_ids(msg: &serde_json::Map<String, Value>) -> Vec<String> {
    let mut out = Vec::new();
    let mut take = |v: Option<&Value>| {
        if let Some(id) = v.and_then(Value::as_str) {
            out.push(id.trim_start_matches("bg-done-").to_owned());
        }
    };
    take(msg.get("promptId"));
    let provenance = msg.get("_meta").and_then(|m| m.get("provenance"));
    take(provenance.and_then(|p| p.get("bgTaskId")));
    for m in provenance
        .and_then(|p| p.get("messages"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .chain(inbox_notice_messages(provenance))
    {
        take(m.pointer("/provenance/bgTaskId"));
        take(m.get("promptId"));
    }
    // The inbox's wake (`inbox_notice`) lists each thread's prompt ids too.
    for thread in inbox_notice_threads(provenance) {
        for id in thread
            .get("promptIds")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            take(Some(id));
        }
    }
    out
}

/// The threads of an acpmux inbox wake (`provenance.kind` `inbox_notice`): how a held task end
/// reaches an idle chat since its exit-0 ends go through the inbox (`bg_notify.rs` `end_hold`).
fn inbox_notice_threads(provenance: Option<&Value>) -> impl Iterator<Item = &Value> {
    provenance
        .filter(|p| p.get("kind").and_then(Value::as_str) == Some("inbox_notice"))
        .and_then(|p| p.get("threads"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
}

/// The messages of every thread of an inbox wake ([`inbox_notice_threads`]).
fn inbox_notice_messages(provenance: Option<&Value>) -> impl Iterator<Item = &Value> {
    inbox_notice_threads(provenance).flat_map(|t| {
        t.get("messages")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
    })
}

/// How long past its deadline a task end held in a subagent's inbox may still wake it before
/// the tick says nothing did ([`held_wake_due`]): the inbox's own timer, then a turn's start.
pub(super) const HELD_WAKE_GRACE_MS: u64 = 2 * 60 * 1000;

/// When acpmux's inbox owes the chat the wake for a task end it holds, if it holds one no turn
/// has taken since: an exit-0 end into an idle chat (and a coordinator's or an orphan's into any)
/// waits in the inbox (`mux` `inbox`, `bg_notify.rs` `end_hold`) up to its `within`, capped by its
/// class's deadline (`prompt_class::due_at`), then starts a turn. Until then the end has not
/// failed to wake the chat: it is on its way (a1193, 2026-11-28: the tick read the gap as "nothing
/// woke it", the Chief told it to go on, and that tell cancelled the turn the inbox started).
pub(super) fn held_wake_due(
    mut held: Vec<(String, u64)>,
    events: &[AcpmuxEvent],
) -> Vec<(String, u64)> {
    /// `prompt_class::RESULT_DEADLINE_MS` / `FYI_DEADLINE_MS`.
    const RESULT_MS: u64 = 15 * 60 * 1000;
    const FYI_MS: u64 = 60 * 60 * 1000;
    // Continue the held ends that preceded the last turn end.
    for e in events.iter().filter(|e| e.dir == "mux") {
        match e.kind.as_str() {
            "inbox" => {
                let provenance = e.msg.get("_meta").and_then(|m| m.get("provenance"));
                let Some(id) = e.msg.get("promptId").and_then(Value::as_str) else {
                    continue;
                };
                let task_end = id.starts_with("bg-done-")
                    || provenance.and_then(|p| p.get("bgTaskId")).is_some();
                let Some(at) = e.at.filter(|_| task_end) else {
                    continue;
                };
                let cap = match e.msg.get("class").and_then(Value::as_str) {
                    Some("block" | "question") => 0,
                    Some("fyi") => FYI_MS,
                    _ => RESULT_MS,
                };
                let within = provenance
                    .and_then(|p| p.get("within"))
                    .and_then(Value::as_u64);
                held.retain(|(h, _)| h != id);
                held.push((
                    id.to_owned(),
                    at.saturating_add(within.map_or(cap, |w| w.min(cap))),
                ));
            }
            // The chat took it (into a running turn, or a wake's turn), or it left the inbox.
            "inbox_noticed" | "inbox_read" | "inbox_removed" => {
                let ids = e.msg.get("promptIds").and_then(Value::as_array);
                let gone: Vec<&str> = ids
                    .into_iter()
                    .flatten()
                    .chain(e.msg.get("promptId"))
                    .filter_map(Value::as_str)
                    .collect();
                held.retain(|(h, _)| !gone.contains(&h.as_str()));
            }
            // A turn started since: it took what the inbox held.
            "turn_started" => held.clear(),
            _ => {}
        }
    }
    held
}

pub(super) fn has_goal(events: &[AcpmuxEvent]) -> bool {
    events
        .iter()
        .any(|e| goal_of(e).is_some_and(|g| !g.is_null()))
}

/// The state of an acpmux `background_turn` record (`started` / `ended`):
/// a turn the agent ran by itself.
fn background_state(event: &AcpmuxEvent) -> Option<&str> {
    (event.dir == "mux" && event.kind == "background_turn")
        .then(|| event.msg.get("state").and_then(Value::as_str))
        .flatten()
}

mod assignment;
mod relay_origin;
pub(super) use assignment::assignment_events;

/// The seq and final words of the last background turn that ended in
/// `events` (its words after its last own tool call), when it said any.
pub(super) fn last_background_reply(events: &[AcpmuxEvent], goal: bool) -> Option<(u64, String)> {
    let mut text: Option<String> = None;
    let mut last = None;
    let mut bracket = None;
    for event in events {
        match background_state(event) {
            Some("started") => {
                bracket = event.msg.get("id");
                text = (goal
                    || event.msg.get("trigger").and_then(Value::as_str)
                        == Some("task_notification"))
                .then(String::new)
            }
            Some("ended") => {
                if let Some(t) = text.take()
                    && event.msg.get("id") == bracket
                    && (goal || event.msg.get("reason").is_none_or(|v| v == "result"))
                    && (goal || event.msg.get("failed") != Some(&Value::Bool(true)))
                    && !t.trim().is_empty()
                {
                    last = Some((event.seq, t.trim().to_owned()));
                }
            }
            _ => {
                let Some(t) = text.as_mut() else { continue };
                if event.msg.get("params").is_some_and(|p| {
                    p.pointer("/_meta/acpmux/subagent").is_some()
                        || p.get("sessionId")
                            .and_then(Value::as_str)
                            .is_some_and(|sid| sid.contains('/'))
                }) {
                    continue;
                }
                if is_own_tool_call(event) {
                    t.clear();
                } else if event.kind == "agent_message_chunk"
                    && let Some(words) = event
                        .msg
                        .get("params")
                        .and_then(|p| p.pointer("/update/content/text"))
                        .and_then(Value::as_str)
                {
                    t.push_str(words);
                }
            }
        }
    }
    last
}

/// Whether the session's goal goes on in `events`: its last goal snapshot
/// has status `active`, or a turn it ran by itself is still open (Codex
/// marks the goal complete inside its last turn and says its final words
/// after). Never once its last event is older than `quiet` at `now` (one
/// with no time counts as young), so a goal Codex dropped holds no one
/// forever. Codex (codex-acp 1.10.0) runs its next turns toward an active
/// goal itself, so a turn end then is not the subagent's end.
pub(super) fn goal_goes_on(events: &[AcpmuxEvent], now: u64, quiet: std::time::Duration) -> bool {
    let active = events
        .iter()
        .rev()
        .find_map(goal_of)
        .is_some_and(|goal| goal.get("status").and_then(Value::as_str) == Some("active"));
    let open =
        has_goal(events) && events.iter().rev().find_map(background_state) == Some("started");
    let young = events
        .iter()
        .rev()
        .find_map(|e| e.at)
        .is_none_or(|at| now.saturating_sub(at) < quiet.as_millis() as u64);
    (active || open) && young
}

/// A tool call of the session itself; a Task subagent's (`<acp>/<toolu>`
/// session, or `_meta.acpmux.subagent`) is not the turn's.
fn is_own_tool_call(event: &AcpmuxEvent) -> bool {
    let params = event.msg.get("params");
    event.kind == "tool_call"
        && !params
            .and_then(|p| p.get("sessionId"))
            .and_then(Value::as_str)
            .is_some_and(|id| id.contains('/'))
        && params
            .and_then(|p| p.pointer("/_meta/acpmux/subagent"))
            .is_none()
}

/// The last non-empty segment of `text` split at `cuts`, trimmed.
fn final_words<'a>(text: &'a str, cuts: &[usize]) -> &'a str {
    let mut end = text.len();
    for &cut in cuts.iter().rev() {
        if cut > end || !text.is_char_boundary(cut) {
            continue;
        }
        let segment = text[cut..end].trim();
        if !segment.is_empty() {
            return segment;
        }
        end = cut;
    }
    text[..end].trim()
}

/// A subagent's report, its replies since its floor: the last one, and when
/// the user stopped it, said so (and no failure note).
pub(super) fn report_of(replies: &[String], cancelled: bool) -> String {
    let last = replies.last().map_or("", |r| r.as_str());
    if !cancelled {
        return if last.is_empty() {
            NO_REPLY_TEXT.to_owned()
        } else {
            last.to_owned()
        };
    }
    let note = format!(
        "(turn failed: {})",
        crate::fold::stop_error("cancelled").unwrap_or_default()
    );
    let text = last.replace(&note, "");
    let text = text.trim();
    if text.is_empty() {
        "(stopped by the user)".to_owned()
    } else {
        format!("(stopped by the user) {text}")
    }
}

/// A child's permission request as a message to the Chief.
pub(super) fn permission_text(name: &str, request: &Value) -> String {
    let call = request.get("toolCall");
    let title = call
        .and_then(|c| c.get("title"))
        .and_then(Value::as_str)
        .unwrap_or("a tool call");
    let input = call
        .and_then(|c| c.get("rawInput"))
        .map(|raw| {
            format!(
                "\nInput: {}",
                raw.to_string().chars().take(600).collect::<String>()
            )
        })
        .unwrap_or_default();
    let options: Vec<String> = request
        .get("options")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|o| {
            let text = |k| o.get(k).and_then(Value::as_str).unwrap_or("");
            format!(
                "{} ({})",
                text("optionId"),
                if text("name").is_empty() {
                    text("kind")
                } else {
                    text("name")
                }
            )
        })
        .collect();
    let options = if options.is_empty() {
        "(none)".to_owned()
    } else {
        options.join(", ")
    };
    format!(
        "[{name}] asks permission: {title}{input}\nOptions: {options}\nNobody can allow it: only the person's cmux app allows, and {name} has no tab there. Deny it with `chief agents deny {name}`, or tell it what to do instead; the host denies it after {} s.",
        crate::approval::PERMISSION_WAIT.as_secs()
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn ev(seq: u64, dir: &str, kind: &str, msg: Value) -> AcpmuxEvent {
        serde_json::from_value(json!({"seq": seq, "at": seq, "dir": dir, "kind": kind, "msg": msg}))
            .unwrap()
    }

    fn update(seq: u64, kind: &str, session: &str, mut update: Value) -> AcpmuxEvent {
        update["sessionUpdate"] = json!(kind);
        ev(
            seq,
            "in",
            kind,
            json!({"method": "session/update", "params": {"sessionId": session, "update": update}}),
        )
    }

    fn say(seq: u64, text: &str) -> AcpmuxEvent {
        update(
            seq,
            "agent_message_chunk",
            "s1",
            json!({"content": {"type": "text", "text": text}}),
        )
    }

    fn tool(seq: u64, session: &str, id: &str) -> AcpmuxEvent {
        update(
            seq,
            "tool_call",
            session,
            json!({"toolCallId": id, "title": "Bash", "rawInput": {"command": "ls"}}),
        )
    }

    fn start(seq: u64) -> AcpmuxEvent {
        ev(seq, "mux", "turn_started", json!({}))
    }

    fn end(seq: u64) -> AcpmuxEvent {
        ev(seq, "mux", "turn_end", json!({"stopReason": "end_turn"}))
    }

    /// Leo, 2026-10-31, on an `a28 → Chief` bubble that held the whole run
    /// glued together ("...skills.Measured: hooks..."): a report is the
    /// subagent's final reply, not every progress line of its turn.
    #[test]
    fn a_report_is_the_reply_after_the_last_tool_call() {
        let events = vec![
            start(1),
            say(2, "Reading the hook config."),
            tool(3, "s1", "t1"),
            say(4, "Measured: hooks add 40 ms."),
            tool(5, "s1", "t2"),
            say(6, "Landed #30079 as a57fc4b."),
            end(7),
        ];
        let (replies, last_end, _) = ended_replies(&events);
        assert_eq!(last_end, Some(7));
        assert_eq!(replies, vec!["Landed #30079 as a57fc4b.".to_owned()]);
    }

    /// A turn that ends on a tool call reports its last words, never the run.
    #[test]
    fn a_turn_ending_on_a_tool_call_reports_its_last_words() {
        let events = vec![
            start(1),
            say(2, "Checking CI."),
            tool(3, "s1", "t1"),
            say(4, "All green; merged."),
            tool(5, "s1", "t2"),
            end(6),
        ];
        let (replies, _, _) = ended_replies(&events);
        assert_eq!(replies, vec!["All green; merged.".to_owned()]);
    }

    /// A Task subagent's own tool calls (`<acp>/<toolu>` sessions) do not
    /// split the reply.
    #[test]
    fn an_inner_subagent_tool_call_does_not_split_the_reply() {
        let events = vec![
            start(1),
            say(2, "Done: "),
            tool(3, "s1/toolu_1", "t1"),
            say(4, "landed."),
            end(5),
        ];
        let (replies, _, _) = ended_replies(&events);
        assert_eq!(replies, vec!["Done: landed.".to_owned()]);
    }

    fn prompt(seq: u64, id: &str) -> AcpmuxEvent {
        ev(seq, "mux", "user_message", json!({"promptId": id}))
    }

    /// User 2026-11-12 (msg 30563, "you're not sending these pills anymore"): a
    /// subagent under `/goal` (goal.rs) first answers its task prompt with only
    /// `ready`. Its session is idle between that turn and the `/goal` turn, and
    /// that `ready` was read as its report: the Chief got "[a1145] ready", and
    /// Home moved the agent's pill off the Chief's reply, marked done. The hold
    /// turn is never a report.
    #[test]
    fn the_goal_hold_turn_is_never_a_report() {
        // The ids subagents.rs gives the task prompt (hold) and the goal prompt.
        let hold = "optchat-sub:a5:task:1794519309421";
        let goal = "optchat-sub:a5:1794519309421";
        let events = vec![prompt(1, hold), start(2), say(3, "ready"), end(4)];
        let (replies, last_end, _) = ended_replies(&events);
        assert_eq!(
            replies,
            Vec::<String>::new(),
            "the hold turn's `ready` is no report"
        );
        assert_eq!(
            last_end, None,
            "the run has not ended: the goal turn comes next"
        );

        let events = vec![
            prompt(1, hold),
            start(2),
            say(3, "ready"),
            end(4),
            prompt(5, goal),
            start(6),
            say(7, "Landed abc..def."),
            end(8),
        ];
        let (replies, last_end, _) = ended_replies(&events);
        assert_eq!(replies, vec!["Landed abc..def.".to_owned()]);
        assert_eq!(last_end, Some(8));
    }

    /// A hold turn that was stopped gets no `/goal` after it (subagents.rs): it
    /// ends the run as cancelled, as before.
    #[test]
    fn a_stopped_hold_turn_still_ends_the_run() {
        let hold = "optchat-sub:a5:task:1794519309421";
        let events = vec![
            prompt(1, hold),
            start(2),
            say(3, "Reading"),
            ev(4, "mux", "turn_end", json!({"stopReason": "cancelled"})),
        ];
        let (_, last_end, cancelled) = ended_replies(&events);
        assert_eq!(last_end, Some(4));
        assert!(cancelled);
    }

    /// One reply with no tool calls stays whole.
    #[test]
    fn a_reply_with_no_tool_calls_stays_whole() {
        let events = vec![start(1), say(2, "Line one.\n\nLine two."), end(3)];
        let (replies, _, _) = ended_replies(&events);
        assert_eq!(replies, vec!["Line one.\n\nLine two.".to_owned()]);
    }
}
