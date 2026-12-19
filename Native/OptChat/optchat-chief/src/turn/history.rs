//! Commit turn history page by page. Rebuild pending buffers and
//! recognize duplicate exits on restart before retiring the session.
use optchat_core::Kind;
use optchat_host::{NewMessage, OptChat};

use super::Orphan;
use crate::acpmux::{AgentPort, Retirement};
use crate::fold::{Entry, TurnFold};
use cmux_chief::acp::SessionStatus;

#[derive(Clone, Copy)]
pub(super) struct Pending {
    terminal: Option<u64>,
    active: Option<u64>,
    moved: Option<u64>,
    background: Option<u64>,
    completed: Option<u64>,
    reply: Option<u64>,
}

impl Pending {
    pub(super) fn of(fold: &TurnFold) -> Self {
        Self {
            terminal: fold.terminal_after(),
            active: fold.active_after(),
            moved: fold.moved_after,
            background: fold.background_after(),
            completed: fold.completed_after,
            reply: fold.reply_after(),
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
            terminal: read(crate::state::terminal_key(session))?,
            active: read(crate::state::active_key(session))?,
            moved: read(crate::state::moved_key(session))?,
            background: read(crate::state::background_key(session))?,
            completed: read(crate::state::completed_key(session))?,
            reply: read(crate::state::reply_key(session))?,
        })
    }

    pub(super) fn changes(self, session: &str, fold: &TurnFold) -> Vec<optchat_host::StateWrite> {
        let mut writes = Vec::new();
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
) -> Result<bool, String> {
    use std::time::{Duration, Instant};
    agents.visit_event_pages(
        session,
        fold.seq(),
        Some(Instant::now() + Duration::from_secs(2)),
        &|| true,
        &mut |page| {
            for event in page {
                if event.valid && event.dir == "mux" && event.kind == "turn_started" {
                    fold.next_history_turn(event.seq.saturating_sub(1));
                }
                fold.apply_history(&event);
            }
        },
    )?;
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
    match adopt_with_reports(agents, chat, orphan, None, None, log)? {
        Adoption::Done(_) => Ok(()),
        Adoption::Deferred => Err(crate::acpmux::NO_CONDITIONAL_CLOSE.into()),
        Adoption::Running => Err("adopted session is still active".into()),
    }
}

pub(crate) struct Follow {
    pub after: u64,
    pub ordinary: bool,
}

pub(crate) enum Adoption {
    Done(Option<Follow>),
    Deferred,
    Running,
}

/// Return the background cursor instead of killing a session that
/// still owes a report. It may come from the move RPC, the durable
/// checkpoint, or a page read for the first time during adoption.
pub(crate) fn adopt_with_reports(
    agents: &dyn AgentPort,
    chat: &OptChat,
    orphan: &Orphan,
    following: Option<u64>,
    observed: Option<SessionStatus>,
    log: &dyn Fn(&str),
) -> Result<Adoption, String> {
    // A session can disappear at any RPC, including the final check
    // after a successful read. Publish the saved fallback exactly once.
    match recover(agents, chat, orphan, following, observed, log) {
        Err(e) if e.contains("no session matches") && chat.status().fatal.is_none() => {
            finish_orphan(chat, &orphan.session).map(|_| Adoption::Done(None))
        }
        result => result,
    }
}

fn recover(
    agents: &dyn AgentPort,
    chat: &OptChat,
    orphan: &Orphan,
    following: Option<u64>,
    observed: Option<SessionStatus>,
    log: &dyn Fn(&str),
) -> Result<Adoption, String> {
    // On a restart we may be the first host to actually deliver Stop.
    // Cancel before reading history. Even a failed history read must not
    // leave this particular session running.
    if orphan.owner_stopped {
        let _ = agents.cancel(&orphan.session);
    }
    let mut revision = orphan
        .after
        .max(crate::state::folded(chat, &orphan.session));
    let was_running = matches!(
        observed,
        Some(SessionStatus::Running | SessionStatus::Waiting)
    );
    match fold_orphan(agents, chat, orphan, following, log) {
        Ok((_, true)) if was_running && !orphan.owner_stopped => return Ok(Adoption::Running),
        Ok((seq, _)) => revision = seq,
        Err(e)
            if !orphan.owner_stopped
                || e.contains("no session matches")
                || chat.status().fatal.is_some() =>
        {
            return Err(e);
        }
        Err(e) => {
            // Stop reached the agent first. Do not purge the only
            // copy of an unsealed reply or terminal receipt if we
            // crashed between a page commit and staging its preview.
            let session = &orphan.session;
            let through = revision.max(crate::state::folded(chat, session));
            // A command can start and exit without a terminal stream.
            // Its final result may be on the first unavailable page.
            if crate::state::uncommitted_work(chat, session)
                || chat
                    .state(&crate::state::active_key(session))
                    .map_err(|e| e.to_string())?
                    .and_then(|v| v.parse::<u64>().ok())
                    .is_some_and(|n| n < through)
            {
                return Err(e);
            }
            for (cursor, preview) in [
                (
                    crate::state::terminal_key(session),
                    crate::state::partial_key(session),
                ),
                (
                    crate::state::reply_key(session),
                    crate::state::draft_key(session),
                ),
            ] {
                // A corrupt pointer cannot be replayed and must not
                // defeat Stop. Check each valid pointer independently.
                let valid = chat
                    .state(&cursor)
                    .ok()
                    .flatten()
                    .and_then(|v| v.parse::<u64>().ok())
                    .is_some_and(|n| n < through);
                if valid && chat.state(&preview).map_err(|e| e.to_string())?.is_none() {
                    return Err(e);
                }
            }
            log(&format!("reading stopped session {session}: {e}"));
        }
    }
    if !orphan.owner_stopped {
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
        if following.is_none()
            && moved.is_none()
            && let Some(after) = background
        {
            // Claude may already be answering in this bracket. A cooperative
            // interrupt here would cut the very reply we need to recover.
            if observed == Some(SessionStatus::Closed) {
                publish_saved(chat, &orphan.session, Some(revision))?;
            }
            return Ok(Adoption::Done(Some(Follow {
                after,
                ordinary: true,
            })));
        }
        if let Some(after) = following.into_iter().chain(moved).chain(background).min() {
            // A closed journal need not contain a final tool exit. There
            // is no foreground left to wait for. Keep the report cursor
            // until its own reader has consumed the durable brackets.
            if observed == Some(SessionStatus::Closed) {
                publish_saved(chat, &orphan.session, Some(revision))?;
                return Ok(Adoption::Done(Some(Follow {
                    after,
                    ordinary: false,
                })));
            }
            // A move receipt says the shell runs in the background.
            // Claude can still issue foreground work after that receipt.
            // Reconstruct foreground tools from before the durable
            // cursor as well. Ready and Idle may lag live adoption.
            let mut check = TurnFold::new();
            let working = busy_tool(agents, &orphan.session, &mut check)?;
            if check.seq() != revision
                || (working
                    && (was_running
                        || !check.only_moved_tools(after, following.is_some() && moved.is_none())))
            {
                return Ok(Adoption::Running);
            }
            if was_running && check.ended().is_none() {
                agents.interrupt_text(&orphan.session, revision)?;
                return Ok(Adoption::Running);
            }
            // The brain saves the follower and removes the foreground
            // cursor together, before starting the first history read.
            return Ok(Adoption::Done(Some(Follow {
                after,
                ordinary: false,
            })));
        }
        // An idle-only close necessarily refuses a text turn too.
        // Only the daemon can fence a correction against a command
        // starting after our last read. Always re-check at close.
        if was_running {
            agents.interrupt_text(&orphan.session, revision)?;
        }
        // The daemon holds the admission locks while checking both
        // revision and idleness. Status alone can be stale until a
        // live host has been adopted and all events have arrived.
        let retained = match agents.retire_session(&orphan.session, revision) {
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
            publish_saved(chat, &orphan.session, Some(revision))?;
            return Ok(Adoption::Done(None));
        }
        if was_running {
            return Ok(Adoption::Running);
        }
        let mut check = TurnFold::new();
        if busy_tool(agents, &orphan.session, &mut check)? || check.seq() != revision {
            return Ok(Adoption::Running);
        }
        if check.ended().is_some() {
            // The foreground is over. Retain the cursor with the
            // preview so cleanup on a later link cannot replay it.
            publish_saved(chat, &orphan.session, Some(revision))?;
        } else if retained {
            return Ok(Adoption::Running);
        }
        return Ok(Adoption::Deferred);
    } else {
        agents.end_session(&orphan.session)?;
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
            (crate::state::terminal_key(session), None),
            (crate::state::active_key(session), None),
            (crate::state::observed_work_key(session), None),
            (crate::state::fold_key(session), Some(after.to_string())),
        ]
    } else {
        crate::state::forget_fold(session).into()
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

fn fold_orphan(
    agents: &dyn AgentPort,
    chat: &OptChat,
    orphan: &Orphan,
    following: Option<u64>,
    log: &dyn Fn(&str),
) -> Result<(u64, bool), String> {
    let after = orphan
        .after
        .max(crate::state::folded(chat, &orphan.session));
    let mut fold = TurnFold::after(after);
    let pending = Pending::read(chat, &orphan.session, after, orphan.owner_stopped, log)?;
    fold.moved_after = pending.moved;
    fold.background_after = pending.background;
    let replay = pending
        .terminal
        .into_iter()
        .chain(pending.active)
        .chain(pending.reply)
        .chain(pending.completed)
        .chain(pending.moved)
        .chain(pending.background)
        .chain(following.filter(|v| *v <= after))
        .min();
    let mut prefix = replay.map(TurnFold::after);
    let mut saved = pending;
    let mut write = Ok(());
    let read = agents.visit_event_pages(
        &orphan.session,
        replay.unwrap_or(after),
        // This runs on the brain's event loop. Give all pages together
        // one short budget. A later attempt starts at the committed page.
        Some(std::time::Instant::now() + std::time::Duration::from_secs(2)),
        &|| true,
        &mut |page| {
            if write.is_err() {
                return;
            }
            let before = fold.seq();
            let mut entries = Vec::new();
            for event in page {
                if event.seq <= after {
                    if let Some(prior) = &mut prefix {
                        prior.apply_history(&event);
                    }
                    continue;
                }
                if let Some(prior) = prefix.take() {
                    fold.restore_pending(
                        prior,
                        pending.reply.is_some(),
                        pending.terminal.is_some(),
                        pending.active.is_some(),
                    );
                }
                entries.extend(fold.apply_history(&event));
            }
            if fold.seq() == before {
                return;
            }
            // Stop can force a close even if the next read fails. Commit
            // this page's receipts before asking for its successor and
            // invalidate a stale preview in the very same transaction.
            // The replay cursor suffices until close, so a long stream
            // never rewrites its whole preview on every page.
            let mut cursors = saved.changes(&orphan.session, &fold);
            if saved.terminal.is_some() {
                cursors.push((crate::state::partial_key(&orphan.session), None));
            }
            // The same reply cursor can now span a longer draft. A
            // crash before staging it must never publish the old prefix.
            if saved.reply.is_some() {
                cursors.push((crate::state::draft_key(&orphan.session), None));
            }
            write = append_folded(chat, &orphan.session, &entries, fold.seq(), cursors, log);
            optchat_host::fault("orphan:after-fold");
            saved = Pending::of(&fold);
        },
    );
    write?;
    if read.is_err() && fold.seq() == after {
        // A partial replay cannot safely replace a previous preview.
        return read.map(|_| (after, false));
    }
    if let Some(prior) = prefix {
        fold.restore_pending(
            prior,
            pending.reply.is_some(),
            pending.terminal.is_some(),
            pending.active.is_some(),
        );
    }
    let working = fold.tool_running() || fold.terminal_after().is_some();
    // Retirement may still report Busy after a successful read.
    // Preserve the open item across that gap even if the correction
    // is on a different page. A real turn_end already closed the reply.
    let defer = !orphan.owner_stopped && fold.open_draft().is_some();
    let entries = if (read.is_ok() && !defer) || orphan.owner_stopped {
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
    read.map(|_| (fold.seq(), working))
}
