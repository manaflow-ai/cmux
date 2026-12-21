//! Commit turn history page by page. Rebuild pending buffers and
//! recognize duplicate exits on restart before retiring the session.
use optchat_core::Kind;
use optchat_host::{NewMessage, OptChat};

use super::Orphan;
use crate::acpmux::{AgentPort, HistoryPass, Retirement};
use crate::fold::{Entry, TurnFold};
use cmux_chief::acp::{SessionStatus, SessionSummary};
use std::collections::HashMap;

#[derive(Clone, Copy)]
pub(super) struct Pending {
    profile_revision: u64,
    terminal: Option<u64>,
    active: Option<u64>,
    moved: Option<u64>,
    background: Option<u64>,
    completed: Option<u64>,
    reply: Option<u64>,
    between: Option<u64>,
}

impl Pending {
    pub(super) fn of(fold: &TurnFold) -> Self {
        Self {
            profile_revision: fold.profile_revision(),
            terminal: fold.terminal_after(),
            active: fold.active_after(),
            moved: fold.moved_after,
            background: fold.background_after(),
            completed: fold.completed_after,
            reply: fold.reply_after(),
            between: None,
        }
    }

    fn read(
        chat: &OptChat,
        session: &str,
        after: u64,
        stopped: bool,
        log: &dyn Fn(&str),
    ) -> Result<Self, String> {
        let cursor = |key: String| -> Result<Option<u64>, String> {
            chat.state(&key)
                .map_err(|e| format!("reading pending cursor {key}: {e}"))?
                .map(|s| {
                    s.parse::<u64>()
                        .ok()
                        .filter(|&n| n < after)
                        .ok_or_else(|| format!("invalid pending cursor {key}"))
                })
                .transpose()
        };
        // Stop has already been delivered. A malformed cursor cannot
        // block recovery of the other buffers, or strand Home forever.
        let read = |key| match cursor(key) {
            Err(error) if stopped && chat.status().fatal.is_none() => {
                log(&error);
                Ok(None)
            }
            result => result,
        };
        Ok(Self {
            profile_revision: 0,
            terminal: read(crate::state::terminal_key(session))?,
            active: read(crate::state::active_key(session))?,
            moved: read(crate::state::moved_key(session))?,
            background: read(crate::state::background_key(session))?,
            completed: read(crate::state::completed_key(session))?,
            reply: read(crate::state::reply_key(session))?,
            between: read(crate::state::between_key(session))?,
        })
    }

    pub(super) fn changes(self, session: &str, fold: &TurnFold) -> Vec<optchat_host::StateWrite> {
        let mut writes = Vec::new();
        if fold.sealed_pi_result() {
            let error = fold.ended().and_then(|e| e.error.as_deref());
            let result = if let Some(error) = error {
                Some(super::recovery_notice(error))
            } else if let Some(missing) = fold.pi_failure() {
                Some(super::recovery_notice(&missing))
            } else {
                fold.final_text()
                    .filter(|text| !text.trim().is_empty())
                    .map(|text| {
                        if crate::membership::is_no_reply(&text) {
                            // Silence also settles the execution. Replaying a
                            // scheduled check could repeat its completed tools.
                            "silent".to_owned()
                        } else {
                            format!("answer:{text}")
                        }
                    })
            };
            if result.is_some() {
                writes.push((crate::state::pi_failed_key(session), result));
            }
        }
        if fold.profile_revision() > self.profile_revision {
            writes.push(fold.profile_write(session));
        }
        if self.moved.is_none()
            && let Some(after) = fold.moved_after
        {
            writes.push((crate::state::moved_key(session), Some(after.to_string())));
        }
        // A completed foreground page may also contain the beginning
        // of a report belonging to the kept session. Save its cursor in
        // the same transaction, before the host acknowledges this page.
        if self.background.is_none()
            && fold.moved_after.is_none()
            && let Some(after) = fold.background_after()
        {
            writes.push((
                crate::state::background_key(session),
                Some(after.to_string()),
            ));
        }
        if self.active != fold.active_after() {
            writes.push((
                crate::state::active_key(session),
                fold.active_after().map(|n| n.to_string()),
            ));
        }
        if self.terminal != fold.terminal_after() {
            writes.push((
                crate::state::terminal_key(session),
                fold.terminal_after().map(|n| n.to_string()),
            ));
        }
        if self.completed != fold.completed_after {
            writes.push((
                crate::state::completed_key(session),
                fold.completed_after.map(|n| n.to_string()),
            ));
        }
        if self.reply != fold.reply_after() {
            writes.push((
                crate::state::reply_key(session),
                fold.reply_after().map(|n| n.to_string()),
            ));
        }
        writes
    }
}

/// Logs folded entries; the session's fold position `seq` commits in
/// the same transaction (a restart resumes after it, so no entry is logged
/// twice and none is skipped).
pub(super) fn append_folded(
    chat: &OptChat,
    session: &str,
    entries: &[Entry],
    seq: u64,
    mut cursors: Vec<optchat_host::StateWrite>,
    log: &dyn Fn(&str),
) -> Result<(), String> {
    let messages: Vec<NewMessage<'_>> = entries
        .iter()
        .map(|e| NewMessage::new(e.kind, &e.text))
        .collect();
    let result = chat.append_with(&messages, |_| {
        cursors.push(crate::state::fold_write(session, seq));
        cursors
    });
    if let Err(e) = result {
        let kinds: Vec<&str> = entries.iter().map(|e| e.kind.as_str()).collect();
        let message = format!(
            "logging {} entries ({}) failed: {e}",
            entries.len(),
            kinds.join(", ")
        );
        log(&message);
        return Err(message);
    }
    Ok(())
}

/// An adopted turn cannot accept steering. A correction can take over
/// from text generation but should leave an in-flight command alone.
/// The last committed fold can lag an entire command or its successor.
pub(crate) fn busy_tool(
    agents: &dyn AgentPort,
    session: &str,
    fold: &mut TurnFold,
    scoped: bool,
) -> Result<bool, String> {
    scan_work(agents, session, fold, HistoryPass::Probe, scoped)
}

fn check_work(
    agents: &dyn AgentPort,
    session: &str,
    fold: &mut TurnFold,
    pass: HistoryPass,
) -> Result<bool, String> {
    scan_work(agents, session, fold, pass, false)
}

fn scan_work(
    agents: &dyn AgentPort,
    session: &str,
    fold: &mut TurnFold,
    pass: HistoryPass,
    foreground_only: bool,
) -> Result<bool, String> {
    agents.recovery_pages(session, fold.seq(), pass, fold, &mut |fold, page| {
        for event in page {
            if fold.scope.observe(event) {
                let scope = std::mem::take(&mut fold.scope);
                if foreground_only {
                    // The previous prompt can still have an unanswered
                    // request, but this reader may only decline its own.
                    *fold = TurnFold::after(event.seq.saturating_sub(1));
                } else {
                    fold.next_history_turn(event.seq.saturating_sub(1));
                }
                fold.scope = scope;
                fold.probed_prompt = event
                    .msg
                    .get("promptId")
                    .and_then(|id| Some((event.seq, id.as_str()?.to_owned())));
            }
            // A reused session has a separate reader for the older
            // report. For a dedicated session this reader must still
            // settle the report's missed asks after the main reply.
            if foreground_only && fold.outside_foreground(event) {
                fold.skip_foreign_ask(event.seq);
            } else {
                fold.apply_history(event);
            }
        }
    })?;
    Ok(fold.expects_carry()
        || (fold.ended().is_none()
            && (fold.tool_running()
                || fold.awaits_permission()
                || fold.terminal_after().is_some())))
}

/// Folds the rest of an orphaned turn into the log, then removes its
/// session. Err leaves the orphan for the next connect. It resumes after
/// the later of the orphan's saved position and the stored fold position.
pub fn adopt_orphan(
    agents: &dyn AgentPort,
    chat: &OptChat,
    orphan: &Orphan,
    log: &dyn Fn(&str),
) -> Result<(), String> {
    match adopt_with_reports(
        agents,
        chat,
        orphan,
        Replay::default(),
        None,
        &mut HashMap::new(),
        log,
    )
    .map_err(|(e, _)| e)?
    {
        Adoption::Done(_) => Ok(()),
        Adoption::Deferred => Err(crate::acpmux::NO_CONDITIONAL_CLOSE.into()),
        Adoption::Running => Err("adopted session is still active".into()),
        Adoption::Stopping(error) => Err(error),
    }
}

/// The report reader can precede the foreground journal boundary.
/// Advancing either cursor must not confer rights over the other.
#[derive(Default, Clone, Copy)]
pub(crate) struct Replay<'a> {
    pub prompt: Option<&'a str>,
    /// Reconnect found an ended prompt while the session was still
    /// running. A newer foreground prompt is not ours to interrupt.
    pub passive: bool,
    pub following: Option<u64>,
    pub admitted_at: Option<u64>,
}

impl Replay<'_> {
    /// Follow a durable handoff only along this exact admission chain.
    /// Never infer ownership from the session name, timing or reply text.
    fn carried_target<'a>(&self, fold: &'a TurnFold) -> Option<&'a str> {
        if fold.scope.root != Some(self.admitted_at?) {
            return None;
        }
        let target = fold.scope.carrying_to.as_deref().or({
            if fold.scope.closed {
                None
            } else {
                fold.scope.prompt.as_deref()
            }
        })?;
        crate::fold::admitted::carried_by(self.prompt?, target).then_some(target)
    }

    fn owns(&self, check: &TurnFold) -> bool {
        self.admitted_at.is_none_or(|seq| {
            check
                .probed_prompt
                .as_ref()
                .is_some_and(|(at, _)| *at == seq)
        })
    }
}

pub(crate) struct Follow {
    pub after: u64,
    pub ordinary: bool,
    /// A successful withdrawal leaves the predecessor as the only
    /// recipient. Its tools still need the same scope after restart.
    pub queued: Option<(u64, std::collections::BTreeSet<String>)>,
}

pub(crate) enum Adoption {
    /// Neither cancellation nor final retirement was confirmed.
    Stopping(String),
    Done(Option<Follow>),
    Deferred,
    Running,
}

/// A queued correction can be behind somebody else's prompt at
/// restart. A successful withdrawal leaves that prompt and the old
/// report reader alone. On a dequeue race only an explicit, still
/// current start permits a session-wide Stop.
pub(crate) fn pending_admission(
    agents: &dyn AgentPort,
    session: &str,
    prompt: &str,
    after: u64,
    delivered: Option<u64>,
    stop: bool,
) -> Result<(Option<Adoption>, Option<crate::state::EarlierWork>), String> {
    let retired = |queued| {
        Some(Adoption::Done(Some(Follow {
            queued,
            // Admission scans start before the preceding report may
            // have committed. Never replay its delivered outbox.
            after: delivered.unwrap_or(after),
            ordinary: true,
        })))
    };
    let removed = if stop {
        agents.remove_queued(session, prompt)
    } else {
        Ok(false)
    };
    use crate::fold::QueuedStop;
    let mut events = TurnFold::after(after);
    let read = agents.recovery_pages(
        session,
        after,
        HistoryPass::Admission,
        &mut events,
        &mut |fold, page| {
            for event in page.iter().filter(|e| e.valid && e.seq > after) {
                if fold.admitted_at.is_none() && !fold.after_withdrawal(event, prompt) {
                    fold.observe_earlier_process(event);
                }
                if event.dir != "mux" {
                    continue;
                }
                let ours = event
                    .msg
                    .get("promptId")
                    .and_then(serde_json::Value::as_str)
                    == Some(prompt);
                fold.scope.observe(event);
                match event.kind.as_str() {
                    "turn_started" if ours && fold.admitted_at.is_none() => {
                        fold.admitted_at = Some(event.seq);
                        fold.queued_stop = Some(QueuedStop::Running);
                    }
                    "turn_started" | "turn_end" | "turn_error"
                        if fold.queued_stop == Some(QueuedStop::Running) =>
                    {
                        fold.queued_stop = None
                    }
                    "user_message" | "queued" | "dequeued"
                        if ours && fold.queued_stop != Some(QueuedStop::Running) =>
                    {
                        fold.queued_stop = Some(QueuedStop::Waiting)
                    }
                    "queue_removed" | "prompt_refused" | "queue_declined" | "turn_result"
                        if ours =>
                    {
                        fold.queued_stop = None
                    }
                    _ => {}
                }
            }
        },
    );
    let carried = (Replay {
        prompt: Some(prompt),
        admitted_at: events.admitted_at,
        ..Default::default()
    })
    .carried_target(&events)
    .is_some();
    if read.is_ok()
        && events.admitted_at.is_none()
        && (matches!(removed, Ok(true)) || events.queued_stop != Some(QueuedStop::Waiting))
    {
        return Ok((
            retired(Some((events.earlier_through, events.earlier_tools))),
            None,
        ));
    }
    let earlier = events
        .admitted_at
        .map(|admitted_at| crate::state::EarlierWork {
            prompt: prompt.to_owned(),
            admitted_at,
            predecessor_through: Some(events.earlier_through.min(admitted_at.saturating_sub(1))),
            delivered_through: delivered.unwrap_or(after),
            tools: events.earlier_tools,
            answers: Vec::new(),
        });
    match read {
        Err(e) if e.contains("no session matches") || e.contains("unknown session") => {
            Ok((Some(Adoption::Done(None)), None))
        }
        Err(e) => Err(e),
        // A crash can lose the brain's second receipt even after the
        // prompt finished. Its journal is authoritative. Only a still
        // running prompt may receive a recovered Stop.
        Ok(()) if !stop && events.admitted_at.is_some() => Ok((None, earlier)),
        Ok(()) if events.queued_stop == Some(QueuedStop::Running) || carried => Ok((None, earlier)),
        Ok(()) if !stop && events.queued_stop == Some(QueuedStop::Waiting) => {
            Ok((Some(Adoption::Running), None))
        }
        Ok(()) if events.queued_stop == Some(QueuedStop::Waiting) => Err(removed
            .err()
            .unwrap_or_else(|| "the queued prompt is changing hands".into())),
        // An ended prompt still identifies the earlier reader. Stop
        // cannot cancel it, but must not forget that boundary.
        Ok(()) => Ok((retired(None), earlier)),
    }
}

/// Return the background cursor instead of killing a session that
/// still owes a report. It may come from the move RPC, the durable
/// checkpoint, or a page read for the first time during adoption.
pub(crate) fn adopt_with_reports(
    agents: &dyn AgentPort,
    chat: &OptChat,
    orphan: &Orphan,
    replay_scope: Replay<'_>,
    observed: Option<SessionStatus>,
    revisions: &mut HashMap<String, (u64, String)>,
    log: &dyn Fn(&str),
) -> Result<Adoption, (String, Option<SessionStatus>)> {
    // The owner might have pressed Stop just before a restart. Deliver it
    // before reading the journal, even if the journal is still unavailable.
    let unconfirmed = orphan.owner_stopped
        && match replay_scope.prompt {
            Some(prompt) => agents.stop_admitted(&orphan.session, prompt),
            None => agents.cancel_for_recovery(&orphan.session),
        }
        .is_err();
    // A session can disappear at any RPC, including the final check
    // after a successful read. Publish the saved fallback exactly once.
    match recover(agents, chat, orphan, replay_scope, observed, revisions, log) {
        Err(e)
            if (e.contains("no session matches")
                || e == "unknown session"
                || e == "events: unknown session")
                && chat.status().fatal.is_none() =>
        {
            if !orphan.owner_stopped {
                verify_saved_answer(agents, chat, &orphan.session, true, revisions, log)
                    .map_err(|e| (e, None))?;
            }
            finish_orphan(chat, &orphan.session)
                .map(|_| Adoption::Done(None))
                .map_err(|e| (e, None))
        }
        Ok(Adoption::Running) if orphan.owner_stopped => {
            agents.rearm_recovery_stop(&orphan.session);
            Ok(Adoption::Running)
        }
        Err(e) if unconfirmed => Ok(Adoption::Stopping(e)),
        Err(e) if orphan.owner_stopped && e != crate::acpmux::READING => {
            // A successful empty cancel can precede adoption. The journal
            // may be down while status is healthy. Probe once per failed
            // read, never once per slice of an outstanding read.
            let status = agents
                .recovery_session(&orphan.session)
                .ok()
                .flatten()
                .map(|s| s.status);
            if matches!(
                status,
                Some(SessionStatus::Running | SessionStatus::Waiting)
            ) {
                agents.rearm_recovery_stop(&orphan.session);
                Ok(Adoption::Running)
            } else {
                Err((e, status))
            }
        }
        Err(e) => Err((e, None)),
        Ok(done) => Ok(done),
    }
}

/// Keep the exact harness seen by the host before the next history
/// read. The answer can be staged on that read and then lose the last
/// session row before a second probe.
pub(crate) fn observe_profile(
    chat: &OptChat,
    revisions: &mut HashMap<String, (u64, String)>,
    summary: &SessionSummary,
    listed: bool,
) -> Result<(), String> {
    let id = &summary.session_id;
    let profile = &summary.harness;
    if profile.is_empty() {
        return Ok(());
    }
    // A watch change can arrive before the initial list or be queued
    // behind an info probe. State revisions start at zero and reset on
    // daemon restart. A tied list loses to either direct observation.
    if let Some((seen, saved)) = revisions.get_mut(id) {
        if summary.state_seq < *seen || (listed && summary.state_seq == *seen) {
            return Ok(());
        }
        if saved == profile {
            *seen = summary.state_seq;
            return Ok(());
        }
    }
    let key = crate::state::pending_profile_key(id);
    if chat.state(&key).map_err(|e| e.to_string())?.as_deref() != Some(profile.as_str()) {
        chat.put_state(&[(key, Some(profile.clone()))])
            .map_err(|e| e.to_string())?;
    }
    revisions.insert(id.clone(), (summary.state_seq, profile.clone()));
    Ok(())
}

/// A fallback can change the harness between the first warning and
/// the last journal page. Verify it before retiring the only session
/// that can report it. Persist a refusal in place of the staged text so
/// a crash between retirement and Home delivery cannot undo the check.
fn verify_saved_answer(
    agents: &dyn AgentPort,
    chat: &OptChat,
    session: &str,
    missing: bool,
    revisions: &mut HashMap<String, (u64, String)>,
    log: &dyn Fn(&str),
) -> Result<Option<CheckedProfile>, String> {
    let key = crate::state::pi_failed_key(session);
    if !chat
        .state(&key)
        .map_err(|e| e.to_string())?
        .is_some_and(|body| body.starts_with("answer:"))
    {
        return Ok(None);
    }
    if !missing && let Some(summary) = agents.recovery_session(session)? {
        // A direct probe may already be on the replacement link while
        // the prior daemon's list is still being dispatched.
        if !summary.harness.is_empty() {
            revisions.remove(session);
        }
        observe_profile(chat, revisions, &summary, false)?;
    }
    // Losing a journal or an info row does not admit an observed profile.
    let key = crate::state::pending_profile_key(session);
    let disk = chat.state(&key).map_err(|e| e.to_string())?;
    let watch = agents.recovery_profile(session)?;
    let live = watch.remember(session, revisions);
    let checked = CheckedProfile {
        watch,
        admitted: live.clone(),
    };
    if live.is_some() && disk != live {
        chat.put_state(&[(key.clone(), live.clone())])
            .map_err(|e| e.to_string())?;
    }
    let Some(profile) = live.as_ref().or(disk.as_ref()) else {
        return Ok(Some(checked));
    };
    let result = agents.recovery_catalog(session, profile);
    checked.validate(chat, session, revisions)?;
    let catalog = result?;
    // Keep the observation until forget_fold commits delivery. A
    // partial retirement may require another pass before then.
    let mut writes = Vec::new();
    if let Err(reason) = crate::harness_gate::admit_profile(&catalog, profile) {
        log(&format!("adopted turn {session}: {reason}"));
        let notice = crate::harness_gate::refusal(&reason);
        writes.push((crate::state::pi_failed_key(session), Some(notice)));
    }
    if !writes.is_empty() {
        chat.put_state(&writes).map_err(|e| e.to_string())?;
    }
    Ok(Some(checked))
}

/// Hold the same watch until the last RPC needed for retirement has
/// returned. A purge can remove the session row before the brain sees
/// the notification that preceded the response.
struct CheckedProfile {
    watch: crate::acpmux::ProfileWatch,
    admitted: Option<String>,
}
impl CheckedProfile {
    fn validate(
        &self,
        chat: &OptChat,
        session: &str,
        revisions: &mut HashMap<String, (u64, String)>,
    ) -> Result<(), String> {
        let latest = self.watch.remember(session, revisions);
        if latest == self.admitted && self.watch.live() {
            return Ok(());
        }
        if latest.is_some() {
            chat.put_state(&[(crate::state::pending_profile_key(session), latest)])
                .map_err(|e| e.to_string())?;
        }
        Err(crate::acpmux::READING.into())
    }
}

fn recover(
    agents: &dyn AgentPort,
    chat: &OptChat,
    orphan: &Orphan,
    replay_scope: Replay<'_>,
    observed: Option<SessionStatus>,
    revisions: &mut HashMap<String, (u64, String)>,
    log: &dyn Fn(&str),
) -> Result<Adoption, String> {
    let was_running = matches!(
        observed,
        Some(SessionStatus::Running | SessionStatus::Waiting)
    );
    // Stop the execution promptly. A failed journal read is never proof
    // of an empty tail, even if the last saved command has a preview.
    // Only a confirmed missing session can publish that fallback.
    let following = replay_scope.following;
    let FoldedOrphan {
        revision,
        working,
        replaced,
        ended,
        carried,
    } = fold_orphan(agents, chat, orphan, replay_scope, log)?;
    if replaced {
        // Another agent has already been admitted. Its text, permissions
        // and session lifetime do not belong to the recovered prompt.
        if !orphan.owner_stopped {
            verify_saved_answer(agents, chat, &orphan.session, false, revisions, log)?;
        }
        publish_saved(chat, &orphan.session, Some(revision))?;
        let moved = chat
            .state(&crate::state::moved_key(&orphan.session))
            .map_err(|e| e.to_string())?
            .map(|s| s.parse::<u64>().map_err(|e| e.to_string()))
            .transpose()?;
        return Ok(Adoption::Done(
            following
                .into_iter()
                .chain(moved)
                .min()
                .map(|after| Follow {
                    queued: None,
                    after,
                    ordinary: false,
                }),
        ));
    }
    if orphan.owner_stopped
        && let Some(target) = carried
    {
        // The initial exact Stop is harmless once its predecessor ended.
        // Recheck the active ID inside the daemon's admission lock.
        if let Err(error) = agents.stop_admitted(&orphan.session, &target) {
            return Ok(Adoption::Stopping(error));
        }
    }
    if working && was_running && !orphan.owner_stopped {
        return Ok(Adoption::Running);
    }
    if !orphan.owner_stopped {
        let checked = verify_saved_answer(agents, chat, &orphan.session, false, revisions, log)?;
        let mut recheck = || {
            if let Some(profile) = &checked {
                profile.validate(chat, &orphan.session, revisions)?;
            }
            Ok::<_, String>(())
        };
        let moved = chat
            .state(&crate::state::moved_key(&orphan.session))
            .map_err(|e| e.to_string())?
            .map(|s| s.parse::<u64>().map_err(|e| e.to_string()))
            .transpose()?;
        let background = chat
            .state(&crate::state::background_key(&orphan.session))
            .map_err(|e| e.to_string())?
            .map(|s| s.parse::<u64>().map_err(|e| e.to_string()))
            .transpose()?;
        let mut verified = None;
        if following.is_none() && moved.is_none() && background.is_some() {
            // A startup banner is also bracketed as a background turn.
            // Only the bracket AFTER the foreground end is a report.
            // Check from the start, including across saved pages and
            // daemon restarts. Nothing here may interrupt a report.
            let mut check = TurnFold::new();
            let check_result = check_work(agents, &orphan.session, &mut check, HistoryPass::Check);
            recheck()?;
            let busy = check_result?;
            if check.seq() != revision || (busy && observed != Some(SessionStatus::Closed)) {
                return Ok(Adoption::Running);
            }
            if let Some(after) = check.background_after() {
                recheck()?;
                if observed == Some(SessionStatus::Closed) {
                    publish_saved(chat, &orphan.session, Some(revision))?;
                }
                return Ok(Adoption::Done(Some(Follow {
                    queued: None,
                    after,
                    ordinary: true,
                })));
            }
            verified = Some(check);
        }
        if let Some(after) = following.into_iter().chain(moved).min() {
            // A closed journal need not contain a final tool exit. There
            // is no foreground left to wait for. Keep the report cursor
            // until its own reader has consumed the durable brackets.
            if observed == Some(SessionStatus::Closed) {
                recheck()?;
                publish_saved(chat, &orphan.session, Some(revision))?;
                return Ok(Adoption::Done(Some(Follow {
                    queued: None,
                    after,
                    ordinary: false,
                })));
            }
            // A move receipt says the shell runs in the background.
            // Claude can still issue foreground work after that receipt.
            // Reconstruct foreground tools from before the durable
            // cursor as well. Ready and Idle may lag live adoption.
            let mut check = TurnFold::new();
            let check_result = check_work(agents, &orphan.session, &mut check, HistoryPass::Check);
            recheck()?;
            let working = check_result?;
            if check.seq() != revision
                || (working
                    && (was_running
                        || !check.only_moved_tools(after, following.is_some() && moved.is_none())))
            {
                return Ok(Adoption::Running);
            }
            if was_running && check.ended().is_none() {
                if replay_scope.passive || !replay_scope.owns(&check) {
                    return Ok(Adoption::Running);
                }
                let interrupted = agents.interrupt_text(&orphan.session, revision);
                recheck()?;
                interrupted?;
                return Ok(Adoption::Running);
            }
            // The brain saves the follower and removes the foreground
            // cursor together, before starting the first history read.
            recheck()?;
            return Ok(Adoption::Done(Some(Follow {
                queued: None,
                after,
                ordinary: false,
            })));
        }
        // An idle-only close necessarily refuses a text turn too.
        // Only the daemon can fence a correction against a command
        // starting after our last read. Always re-check at close.
        if was_running {
            if replay_scope.passive {
                return Ok(Adoption::Running);
            }
            if replay_scope.admitted_at.is_some() {
                let mut check = verified.take().unwrap_or_default();
                if check.seq() == 0 {
                    let active =
                        check_work(agents, &orphan.session, &mut check, HistoryPass::Check);
                    recheck()?;
                    if active? {
                        return Ok(Adoption::Running);
                    }
                }
                if check.seq() != revision || !replay_scope.owns(&check) || check.ended().is_some()
                {
                    return Ok(Adoption::Running);
                }
                verified = Some(check);
            }
            let interrupted = agents.interrupt_text(&orphan.session, revision);
            recheck()?;
            interrupted?;
        }
        // The daemon holds the admission locks while checking both
        // revision and idleness. Status alone can be stale until a
        // live host has been adopted and all events have arrived.
        let retirement = agents.retire_verified(
            &orphan.session,
            revision,
            checked.as_ref().map(|profile| &profile.watch),
        );
        // A lost response can follow a completed purge. Consume the
        // last observation on this link even on failure, before a new
        // daemon has to recover from the durable record alone.
        recheck()?;
        let retained = match retirement {
            Ok(Retirement::Closed) => {
                return finish_orphan(chat, &orphan.session).map(|_| Adoption::Done(None));
            }
            Ok(Retirement::Busy) => return Ok(Adoption::Running),
            Ok(Retirement::Retained) => true,
            Err(e) if e == crate::acpmux::NO_CONDITIONAL_CLOSE => false,
            Err(e) => return Err(e),
        };
        // Closed sessions can retain a journal. Never kill one just to
        // collect the interrupted preview.
        if observed == Some(SessionStatus::Closed) {
            // The legacy daemon can still serve this journal after a
            // crash. Remove the cursor together with the orphan record.
            recheck()?;
            publish_saved(chat, &orphan.session, Some(revision))?;
            return Ok(Adoption::Done(None));
        }
        if was_running {
            return Ok(Adoption::Running);
        }
        // Consume a completed paged read once. Starting a second full
        // read here can permanently starve a slow legacy journal.
        let check = if let Some(check) = verified {
            check
        } else {
            let mut check = TurnFold::new();
            let check_result = check_work(agents, &orphan.session, &mut check, HistoryPass::Check);
            recheck()?;
            if check_result? || check.seq() != revision {
                return Ok(Adoption::Running);
            }
            check
        };
        recheck()?;
        if check.ended().is_some() {
            // The foreground is over. Retain the cursor with the
            // preview so cleanup on a later link cannot replay it.
            publish_saved(chat, &orphan.session, Some(revision))?;
        } else if retained {
            return Ok(Adoption::Running);
        }
        return Ok(Adoption::Deferred);
    } else {
        // A completed foreground does not own earlier work. Even an
        // idle daemon can have an unread report. Let its reader do
        // the final conditional close after it consumes the journal.
        let follower = if replay_scope.admitted_at.is_some() {
            let moved = chat
                .state(&crate::state::moved_key(&orphan.session))
                .map_err(|e| e.to_string())?
                .map(|s| s.parse::<u64>().map_err(|e| e.to_string()))
                .transpose()?;
            following
                .into_iter()
                .chain(moved)
                .min()
                .map(|after| Follow {
                    queued: None,
                    after,
                    ordinary: false,
                })
        } else {
            None
        };
        if ended && follower.is_some() {
            publish_saved(chat, &orphan.session, Some(revision))?;
            return Ok(Adoption::Done(follower));
        }
        // A successful cancel acknowledges delivery, not completion.
        // The command's exit or another item can still race this drain.
        match agents.retire_session(&orphan.session, revision) {
            Ok(Retirement::Closed) => {}
            Ok(Retirement::Busy) => return Ok(Adoption::Running),
            Ok(Retirement::Retained) => {
                publish_saved(chat, &orphan.session, Some(revision))?;
                if follower.is_some() {
                    return Ok(Adoption::Done(follower));
                }
                return Ok(Adoption::Deferred);
            }
            Err(e) if e == crate::acpmux::NO_CONDITIONAL_CLOSE => {
                // Older daemons have no safe purge. Check the end of the
                // journal again after observing idle, since the first
                // read could have been in flight before cancellation.
                let Some(info) = agents.recovery_session(&orphan.session)? else {
                    return Ok(Adoption::Running);
                };
                if !matches!(
                    info.status,
                    SessionStatus::Closed | SessionStatus::Idle | SessionStatus::Ready
                ) {
                    return Ok(Adoption::Running);
                }
                let mut check = TurnFold::new();
                let active =
                    check_work(agents, &orphan.session, &mut check, HistoryPass::DrainCheck)?;
                if check.seq() != revision {
                    return Ok(Adoption::Running);
                }
                if info.status == SessionStatus::Closed {
                    // A closed host has no live agent to accept Stop.
                    // Its verified final journal is independently conclusive.
                    publish_saved(chat, &orphan.session, Some(revision))?;
                    return Ok(Adoption::Done(None));
                }
                if active || (info.status == SessionStatus::Ready && check.ended().is_none()) {
                    return Ok(Adoption::Running);
                }
                publish_saved(chat, &orphan.session, Some(revision))?;
                return Ok(Adoption::Deferred);
            }
            Err(e) => return Err(e),
        }
    }
    finish_orphan(chat, &orphan.session).map(|_| Adoption::Done(None))
}

/// Publish only after the session has actually ended. While a close
/// fails an unfinished command can still deliver an authoritative exit.
/// This commit is idempotent if the host dies between close and cleanup.
pub(crate) fn finish_orphan(chat: &OptChat, session: &str) -> Result<(), String> {
    publish_saved(chat, session, None)
}

fn publish_saved(chat: &OptChat, session: &str, retain: Option<u64>) -> Result<(), String> {
    let writes = if let Some(after) = retain {
        vec![
            (crate::state::partial_key(session), None),
            (crate::state::draft_key(session), None),
            (crate::state::reply_key(session), None),
            (crate::state::between_key(session), None),
            (crate::state::terminal_key(session), None),
            (crate::state::active_key(session), None),
            (crate::state::observed_work_key(session), None),
            (crate::state::fold_key(session), Some(after.to_string())),
        ]
    } else {
        let receipt = crate::state::pi_failed_key(session);
        crate::state::forget_fold(session)
            .into_iter()
            .filter(|(key, _)| *key != receipt)
            .collect()
    };
    let staged = chat
        .state(&crate::state::partial_key(session))
        .map_err(|e| format!("reading interrupted terminal results: {e}"))?;
    let draft = chat
        .state(&crate::state::draft_key(session))
        .map_err(|e| format!("reading interrupted reply: {e}"))?;
    if staged.is_none() && draft.is_none() {
        if retain.is_some() {
            return Ok(());
        }
        return chat.put_state(&writes).map_err(|e| e.to_string());
    }
    let pending: Vec<String> = staged
        .as_deref()
        .map(serde_json::from_str)
        .transpose()
        .map_err(|e| format!("reading terminal preview: {e}"))?
        .unwrap_or_default();
    let messages: Vec<_> = pending
        .iter()
        .map(|text| NewMessage::new(Kind::Echo, text))
        .chain(draft.iter().map(|text| NewMessage::new(Kind::Talk, text)))
        .collect();
    chat.append_with(&messages, |_| writes)
        .map(|_| ())
        .map_err(|e| format!("saving interrupted terminal results: {e}"))
}

pub(super) fn stage_draft(session: &str, text: &str) -> optchat_host::StateWrite {
    (
        crate::state::draft_key(session),
        (!text.is_empty()).then(|| text.to_owned()),
    )
}

/// Stage bounded previews without clearing the replay cursor. A
/// successful exit on the next read supersedes the preview.
pub(super) fn stage_terminal(
    fold: &mut TurnFold,
    session: &str,
) -> Result<optchat_host::StateWrite, String> {
    let preview = fold.take_incomplete_terminals();
    let staged = if preview.is_empty() {
        None
    } else {
        Some(serde_json::to_string(&preview).map_err(|e| e.to_string())?)
    };
    Ok((crate::state::partial_key(session), staged))
}

struct FoldedOrphan {
    carried: Option<String>,
    revision: u64,
    working: bool,
    replaced: bool,
    ended: bool,
}

fn fold_orphan(
    agents: &dyn AgentPort,
    chat: &OptChat,
    orphan: &Orphan,
    replay_scope: Replay<'_>,
    log: &dyn Fn(&str),
) -> Result<FoldedOrphan, String> {
    let after = orphan
        .after
        .max(crate::state::folded(chat, &orphan.session));
    let pending = Pending::read(chat, &orphan.session, after, orphan.owner_stopped, log)?;
    let replay = pending
        .terminal
        .into_iter()
        .chain(pending.active)
        .chain(pending.between)
        .chain(pending.reply)
        .chain(pending.completed)
        .chain(pending.moved)
        .chain(pending.background)
        .chain(replay_scope.following.filter(|v| *v <= after))
        .chain(
            replay_scope
                .admitted_at
                .filter(|v| *v <= after)
                .map(|v| v.saturating_sub(1)),
        )
        .min();
    let mut fold = TurnFold::after(replay.unwrap_or(after));
    if let Some(value) = chat
        .state(&crate::state::pi_key(&orphan.session))
        .map_err(|e| e.to_string())?
    {
        fold.restore_profiles(&value)?;
    }
    let mut between_after = pending.between;
    let mut between = super::reuse::Between::new(between_after.unwrap_or(after));
    let mut restoring = replay.is_some();
    let mut resume = |fold: &mut TurnFold| {
        if std::mem::take(&mut restoring) {
            let prior = std::mem::replace(fold, TurnFold::after(after));
            fold.restore_pending(
                prior,
                pending.reply.is_some(),
                pending.terminal.is_some(),
                pending.active.is_some(),
            );
        }
        fold.moved_after = fold.moved_after.or(pending.moved);
        fold.background_after = fold.background_after.or(pending.background);
    };
    let mut saved = pending;
    let mut write = Ok(());
    let read = agents.recovery_pages(
        &orphan.session,
        replay.unwrap_or(after),
        if orphan.owner_stopped {
            HistoryPass::Drain
        } else {
            HistoryPass::Fold
        },
        &mut fold,
        &mut |fold, page| {
            if write.is_err() {
                return;
            }
            let before = after.max(fold.seq());
            let mut entries = Vec::new();
            for event in page {
                if replay_scope
                    .admitted_at
                    .is_some_and(|start| event.seq < start)
                {
                    if event.valid && event.seq > fold.seq() {
                        let ours = replay_scope.prompt.is_some_and(|prompt| {
                            event.dir == "mux"
                                && event.kind == "user_message"
                                && event.msg.get("promptId").and_then(|p| p.as_str())
                                    == Some(prompt)
                        });
                        if !ours {
                            if event.seq > after {
                                between.record(event, &mut entries);
                            } else if pending.between.is_some_and(|cursor| event.seq > cursor) {
                                // Reconstruct the open item only. Any entries this
                                // prefix produced already committed with the page.
                                between.record(event, &mut Vec::new());
                            }
                        }
                        fold.observe_before_start(event);
                    }
                    continue;
                }
                if event.seq > after && Some(event.seq) == replay_scope.admitted_at {
                    between.finish(&mut entries);
                }
                if let Some(admitted) = replay_scope.admitted_at {
                    fold.scope.observe(event);
                    if fold.scope.root.is_some_and(|start| start > admitted) {
                        break;
                    }
                }
                if event.seq <= after {
                    if replay.is_some() {
                        fold.apply_history(event);
                    }
                    continue;
                }
                resume(fold);
                fold.observe_background_candidate(event);
                entries.extend(fold.apply_history(event));
            }
            if fold.seq() <= before {
                return;
            }
            // Publish each receipt with the cursor and current preview.
            // The next page may be slow or the last one on this link.
            let mut cursors = saved.changes(&orphan.session, fold);
            let next = replay_scope
                .admitted_at
                .filter(|start| fold.seq() < *start)
                .and_then(|_| between.pending_after());
            if between_after != next {
                cursors.push((
                    crate::state::between_key(&orphan.session),
                    next.map(|v| v.to_string()),
                ));
                between_after = next;
            }
            if saved.terminal.is_some() || fold.terminal_after().is_some() {
                let outputs = fold.pending_terminals();
                let preview = if outputs.is_empty() {
                    None
                } else {
                    match serde_json::to_string(&outputs) {
                        Ok(encoded) => Some(encoded),
                        Err(e) => {
                            write = Err(e.to_string());
                            return;
                        }
                    }
                };
                cursors.push((crate::state::partial_key(&orphan.session), preview));
            }
            if let Some(text) = fold.open_draft() {
                cursors.push(stage_draft(&orphan.session, text));
            } else if saved.reply.is_some() {
                cursors.push((crate::state::draft_key(&orphan.session), None));
            }
            write = append_folded(chat, &orphan.session, &entries, fold.seq(), cursors, log);
            optchat_host::fault("orphan:after-fold");
            saved = Pending::of(fold);
        },
    );
    write?;
    read?;
    resume(&mut fold);
    let working = fold.tool_running() || fold.terminal_after().is_some();
    // Retirement may still report Busy after a successful read.
    // Preserve the open item across that gap even if the correction
    // is on a different page. A real turn_end already closed the reply.
    let defer = fold.open_draft().is_some();
    let entries = if !defer {
        fold.finish(None)
    } else {
        Vec::new()
    };
    let mut cursors = saved.changes(&orphan.session, &fold);
    if let Some(text) = fold.open_draft() {
        cursors.push(stage_draft(&orphan.session, text));
    } else if saved.reply.is_some() && saved.reply != fold.reply_after() {
        cursors.push((crate::state::draft_key(&orphan.session), None));
    }
    if fold.terminal_after().is_some() || saved.terminal.is_some() {
        cursors.push(stage_terminal(&mut fold, &orphan.session)?);
    }
    if !entries.is_empty() || !cursors.is_empty() {
        append_folded(chat, &orphan.session, &entries, fold.seq(), cursors, log)?;
    }
    let replaced = replay_scope
        .admitted_at
        .is_some_and(|at| fold.scope.root.is_some_and(|seq| seq > at));
    Ok(FoldedOrphan {
        carried: replay_scope.carried_target(&fold).map(str::to_owned),
        revision: fold.seq(),
        working,
        replaced,
        ended: fold.scope.closed && !fold.expects_carry(),
    })
}
