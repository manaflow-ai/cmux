//! The Mux's side of the Program Resume Protocol (OSC 7577,
//! docs/program-resume.md): the token of each terminal's pty, the reports its
//! programs print (checked on the terminal's reader, in output order) and
//! the owner checks at each prompt.
//!
//! The token is minted at each pty launch (`Surface::spawn_prelude`), set
//! only in that pty's first process's environment, and kept in the registry
//! under the terminal's public id so a restarted daemon still verifies the
//! living pane's reports. No socket reply, log or state file outside the
//! registry carries it.

use std::collections::HashMap;
use std::time::{SystemTime, UNIX_EPOCH};

use super::*;
use crate::program_resume::report::{Verdict, evaluate};
use crate::program_resume::{EXIT_GRACE_MS, PendingReports};
use crate::workspace_registry::program_resume_store::ProgramResumeRecord;

// The offer to turn on an agent CLI's hooks rides on the command start this module reads.
#[path = "agent_resume_offer.rs"]
mod agent_resume_offer;
pub use agent_resume_offer::AgentResumeMatcher;
pub(crate) use agent_resume_offer::{offers_enabled as agent_resume_offers_enabled, program_word};

/// What the Mux keeps in memory for OSC 7577.
#[derive(Default)]
pub(crate) struct ProgramResumeState {
    /// Token by terminal public id (this daemon's launches, and those read
    /// back from the registry).
    tokens: HashMap<String, String>,
    /// Whether a terminal (stable host id) holds records; absent: not read yet.
    has_records: HashMap<String, bool>,
    /// The first process of each terminal's pty (by public id), as kept.
    first: HashMap<String, u32>,
    /// The time of the last verified report of each (terminal, pid), kept
    /// after its record is cleared or rejected, so bytes of an earlier
    /// report shown again (a `cat` of a log, a pager, scrollback redrawn)
    /// never bring a record back; and that report, so the same bytes are
    /// not read twice.
    last_report: HashMap<(String, u32), (u64, Vec<u8>)>,
    /// Resumes typed after a crash (by stable host id), watched until the
    /// shell's next prompt: the ledger then says how long each one ran.
    resumed: HashMap<String, ResumeWatch>,
}

/// A typed resume: its ledger line, when it was typed, and whether the
/// shell started a command since (OSC 133 `C`). A prompt counts as its end
/// only after that start, so the prompt it was typed on never does.
struct ResumeWatch {
    line: Value,
    typed_at_ms: u64,
    command_started: bool,
}

pub(crate) fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or_default()
}

/// Whether the record's owner is the process it was when its report was
/// accepted. An owner already gone then (no start kept) is never alive: a
/// later process under its pid is another one.
fn owner_lives(record: &ProgramResumeRecord) -> bool {
    record.owner_start.is_some_and(|kept| {
        crate::process_resources::process_start(record.owner_pid)
            .is_some_and(|start| start.0 == kept)
    })
}

impl Mux {
    /// A new token for the pty about to start for `terminal`, kept for its
    /// reports. `None` when no secure random source answers, or the daemon
    /// runs as root: then the pane gets an empty token and nothing verifies.
    pub(crate) fn mint_program_resume_token(&self, terminal: &TerminalPublicId) -> Option<String> {
        if crate::program_resume::elevated() {
            return None;
        }
        let token = crate::program_resume::mint_token()?;
        let stored = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .set_program_resume_token(terminal.as_str(), &token, now_ms());
        if let Err(error) = stored {
            eprintln!("cmux-tui: could not keep a program resume token: {error:#}");
        }
        self.program_resume
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .tokens
            .insert(terminal.as_str().to_string(), token.clone());
        Some(token)
    }

    fn program_resume_token(&self, terminal: &TerminalPublicId) -> Option<String> {
        if let Some(token) = self
            .program_resume
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .tokens
            .get(terminal.as_str())
        {
            return Some(token.clone());
        }
        let token = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .program_resume_token(terminal.as_str())
            .ok()
            .flatten()?;
        self.program_resume
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .tokens
            .insert(terminal.as_str().to_string(), token.clone());
        Some(token)
    }

    /// The pane's first process: the surface's own, kept for a later daemon
    /// (one adopting the pane may not know it), else the kept one while it
    /// is still the same process.
    fn first_process(&self, public: &TerminalPublicId, surface: &Surface) -> Option<u32> {
        if let Some(pid) = surface.process_id() {
            let known = self
                .program_resume
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .first
                .insert(public.as_str().to_string(), pid);
            if known != Some(pid) {
                let start = crate::process_resources::process_start(pid).map(|start| start.0);
                let _ = self
                    .workspace_registry
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner)
                    .set_program_resume_first(public.as_str(), pid, start);
            }
            return Some(pid);
        }
        let (pid, start) = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .program_resume_first(public.as_str())
            .ok()
            .flatten()?;
        let now = crate::process_resources::process_start(pid).map(|start| start.0);
        (now.is_some() && (start.is_none() || now == start)).then_some(pid)
    }

    fn note_program_resume_records(&self, terminal_id: &str, held: bool) {
        self.program_resume
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .has_records
            .insert(terminal_id.to_string(), held);
    }

    /// Apply what one terminal's output brought: its OSC 7577 reports, in
    /// order, then the owner check of a prompt start. On the mux's terminal
    /// publisher (or the thread that settles an ended terminal), with no
    /// terminal lock held.
    pub(crate) fn apply_program_resume(&self, surface: &Surface, pending: PendingReports) {
        if crate::program_resume::elevated() {
            return;
        }
        let Some(identity) = surface.terminal_host_identity() else { return };
        let terminal_id = identity.terminal_id;
        self.step_resume_watch(&terminal_id, &pending);
        if let Some(program) = pending.started_program.as_deref() {
            self.offer_agent_resume(surface, program);
        }
        if pending.bodies.is_empty() && !pending.prompt_started {
            return;
        }
        let first =
            surface.terminal_public_id().and_then(|public| self.first_process(public, surface));
        if !pending.bodies.is_empty()
            && let (Some(public), Some(first)) = (surface.terminal_public_id(), first)
            && let Some(token) = self.program_resume_token(public)
        {
            for body in &pending.bodies {
                self.apply_program_resume_report(&terminal_id, first, &token, body);
            }
        }
        if pending.prompt_started {
            self.check_program_resume_owners(&terminal_id);
        }
    }

    /// Watch the resume typed on terminal `terminal_id` (stable host id),
    /// whose ledger line is `line`, until the shell's next prompt.
    pub(in crate::mux) fn watch_resume(&self, terminal_id: String, line: Value, typed_at_ms: u64) {
        let watch = ResumeWatch { line, typed_at_ms, command_started: false };
        self.program_resume
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .resumed
            .insert(terminal_id, watch);
    }

    /// Stop watching terminal `terminal_id`'s resume (it was not typed).
    pub(in crate::mux) fn forget_resume_watch(&self, terminal_id: &str) {
        self.program_resume
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .resumed
            .remove(terminal_id);
    }

    /// The prompt after a watched resume's command start ends it: one
    /// `resume_exit` ledger line with how long it ran (a resume that ended
    /// at once shows as such).
    fn step_resume_watch(&self, terminal_id: &str, pending: &PendingReports) {
        if !pending.command_started && !pending.prompt_started {
            return;
        }
        let ended = {
            let mut state = self.program_resume.lock().unwrap_or_else(PoisonError::into_inner);
            let Some(watch) = state.resumed.get_mut(terminal_id) else { return };
            // The prompt ends the resume only after its command started: in
            // an earlier take, or before the prompt in this one (an `A`
            // before a `C` in one take is the prompt it was typed on).
            let ended =
                pending.prompt_after_command || (watch.command_started && pending.prompt_started);
            watch.command_started |= pending.command_started;
            if !ended {
                return;
            }
            state.resumed.remove(terminal_id)
        };
        let Some(watch) = ended else { return };
        let now = crate::session_ledger::now_ms();
        let mut line = watch.line;
        if let Some(fields) = line.as_object_mut() {
            fields.remove("outcome");
            fields.remove("why");
            fields.remove("command");
            fields.insert("event".into(), "resume_exit".into());
            fields.insert("at_ms".into(), now.into());
            fields.insert("ran_ms".into(), now.saturating_sub(watch.typed_at_ms).into());
        }
        if let Err(error) = crate::session_ledger::append(&line) {
            eprintln!("cmux-tui: the session ledger did not take a resume's end: {error}");
        }
    }

    fn apply_program_resume_report(&self, terminal_id: &str, first: u32, token: &str, body: &[u8]) {
        let now = now_ms();
        let mut registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
        let held = registry.program_resume_records(Some(terminal_id)).unwrap_or_default();
        let seen = self
            .program_resume
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .last_report
            .iter()
            .filter(|((terminal, _), _)| terminal == terminal_id)
            .map(|((_, pid), (time, body))| (*pid, *time, body.clone()))
            .collect::<Vec<_>>();
        if seen.iter().any(|(_, _, seen)| seen.as_slice() == body) {
            return;
        }
        let last_time = |pid: u32| {
            held.iter()
                .filter(|record| record.owner_pid == pid)
                .map(|record| record.last_time)
                .chain(seen.iter().filter(|(seen, ..)| *seen == pid).map(|(_, time, _)| *time))
                .max()
        };
        let verdict = evaluate(body, token, now / 1000, last_time);
        if let Verdict::Reject { pid, time, .. }
        | Verdict::Clear { pid, time }
        | Verdict::Report { pid, time, .. } = &verdict
        {
            self.program_resume
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .last_report
                .insert((terminal_id.to_string(), *pid), (*time, body.to_vec()));
        }
        let result = match verdict {
            Verdict::Ignore => return,
            Verdict::Reject { pid, why, .. } => {
                eprintln!(
                    "cmux-tui: terminal {terminal_id}: program resume report rejected ({why})"
                );
                registry.remove_program_resume_owner(terminal_id, pid).map(drop)
            }
            Verdict::Clear { pid, .. } => {
                registry.remove_program_resume_owner(terminal_id, pid).map(drop)
            }
            Verdict::Report { pid, time, argv, cwd } => {
                let known = held.iter().any(|record| record.owner_pid == pid);
                match accepted_owner(pid, first, known) {
                    Err(why) => {
                        eprintln!(
                            "cmux-tui: terminal {terminal_id}: program resume report rejected ({why})"
                        );
                        registry.remove_program_resume_owner(terminal_id, pid).map(drop)
                    }
                    Ok(owner) => {
                        let cwd_from_key = cwd.is_some();
                        let cwd = cwd.or_else(|| crate::platform::process_cwd_of(pid));
                        let others: Vec<&ProgramResumeRecord> = held
                            .iter()
                            .filter(|record| record.owner_pid != pid && record.state == "active")
                            .collect();
                        // The restore rule's "ancestor": the nearest owner
                        // above this one, not only its parent (a shell sits
                        // between Claude and a `claude -p` it ran).
                        let owners: Vec<u32> = others
                            .iter()
                            .filter(|record| owner_lives(record))
                            .map(|record| record.owner_pid)
                            .collect();
                        let above = owner.start.and_then(|_| {
                            crate::program_resume::nearest_ancestor_among(pid, first, &owners)
                        });
                        for other in &others {
                            if !owner_lives(other) {
                                // Gone with no prompt since (a TUI holds the
                                // pane): noted now, dropped after the grace.
                                if other.exited_at_ms.is_none() {
                                    let _ = registry.stamp_program_resume_exit(
                                        terminal_id,
                                        other.owner_pid,
                                        now,
                                    );
                                }
                            } else if owner.start.is_some()
                                && other.owner_ppid.is_none_or(|ppid| !owners.contains(&ppid))
                                && crate::program_resume::nearest_ancestor_among(
                                    other.owner_pid,
                                    first,
                                    &[pid],
                                )
                                .is_some()
                            {
                                // This owner reported after one it runs: that
                                // one's ancestor is now this one.
                                let mut nested = (*other).clone();
                                nested.owner_ppid = Some(pid);
                                let _ = registry.put_program_resume(&nested);
                            }
                        }
                        registry.put_program_resume(&ProgramResumeRecord {
                            terminal_id: terminal_id.to_string(),
                            owner_pid: pid,
                            owner_start: owner.start,
                            owner_ppid: above.or(owner.ppid),
                            argv,
                            cwd,
                            cwd_from_key,
                            accepted_at_ms: now,
                            last_time: time,
                            // An owner already gone when its report is read
                            // (it printed and exited) counts from now.
                            exited_at_ms: owner.start.is_none().then_some(now),
                            state: "active".to_string(),
                        })
                    }
                }
            }
        };
        if let Err(error) = result {
            eprintln!("cmux-tui: terminal {terminal_id}: program resume record: {error:#}");
        }
        let held =
            registry.program_resume_records(Some(terminal_id)).is_ok_and(|held| !held.is_empty());
        drop(registry);
        self.note_program_resume_records(terminal_id, held);
    }

    /// A prompt started: the shell has the terminal back. An owner seen gone
    /// is noted; one gone longer than the exit grace loses its record.
    fn check_program_resume_owners(&self, terminal_id: &str) {
        let known = self
            .program_resume
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .has_records
            .get(terminal_id)
            .copied();
        if known == Some(false) {
            return;
        }
        let now = now_ms();
        let mut registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
        let held = registry.program_resume_records(Some(terminal_id)).unwrap_or_default();
        let mut gone = Vec::new();
        for record in held.iter().filter(|record| record.state == "active") {
            if owner_lives(record) {
                continue;
            }
            match record.exited_at_ms {
                Some(exited) if now.saturating_sub(exited) > EXIT_GRACE_MS => {
                    gone.push(record.owner_pid);
                }
                Some(_) => {}
                None => {
                    let _ = registry.stamp_program_resume_exit(terminal_id, record.owner_pid, now);
                }
            }
        }
        if !gone.is_empty() {
            let _ = registry.drop_program_resume_records(terminal_id, &gone);
        }
        let remaining = held.len().saturating_sub(gone.len());
        drop(registry);
        self.note_program_resume_records(terminal_id, remaining > 0);
    }

    /// The records of one terminal (stable host id), or of every terminal.
    /// Never the token.
    pub(crate) fn program_resume_records(
        &self,
        terminal_id: Option<&str>,
    ) -> anyhow::Result<Vec<ProgramResumeRecord>> {
        self.workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .program_resume_records(terminal_id)
    }

    /// The record a respawn of `terminal_id` resumes, if any, decided at the
    /// respawn's start (`started_ms`): the newest record whose owner had not
    /// exited by then (or within the exit grace before), that was not being
    /// resumed already (a resume that never reported failed: dropped, not
    /// tried again), and whose reported directory still exists. Every other
    /// record of the terminal is dropped.
    pub(in crate::mux) fn program_resume_candidate(
        &self,
        terminal_id: &str,
        started_ms: u64,
    ) -> Option<ProgramResumeRecord> {
        let mut registry = self.workspace_registry.lock().unwrap_or_else(PoisonError::into_inner);
        let held = registry.program_resume_records(Some(terminal_id)).ok()?;
        let usable = |record: &ProgramResumeRecord| {
            record.state == "active"
                && record
                    .exited_at_ms
                    .is_none_or(|exited| exited.saturating_add(EXIT_GRACE_MS) >= started_ms)
                && (!record.cwd_from_key
                    || record.cwd.as_deref().is_some_and(|cwd| Path::new(cwd).is_dir()))
        };
        // The ancestor wins (the specification's restore rule): the topmost
        // owner above a nested one (`owner_ppid`: the nearest owner above it
        // at acceptance, else its parent), the newest such; else the newest.
        let candidates: Vec<&ProgramResumeRecord> =
            held.iter().filter(|record| usable(record)).collect();
        // By index into `candidates`: the candidate whose owner is `at`'s
        // `owner_ppid`.
        let above = |at: usize| {
            let record = candidates.get(at)?;
            let ppid = record.owner_ppid?;
            candidates
                .iter()
                .position(|other| other.owner_pid == ppid && other.owner_pid != record.owner_pid)
        };
        let topmost = |mut at: usize| {
            for _ in 0..candidates.len() {
                match above(at) {
                    Some(parent) => at = parent,
                    None => break,
                }
            }
            at
        };
        let chosen = (0..candidates.len())
            .rev()
            .find(|at| above(*at).is_some())
            .map(topmost)
            .or_else(|| candidates.len().checked_sub(1))
            .and_then(|at| candidates.get(at))
            .map(|record| (*record).clone());
        let dropped: Vec<u32> = held
            .iter()
            .filter(|record| {
                chosen.as_ref().is_none_or(|chosen| chosen.owner_pid != record.owner_pid)
            })
            .map(|record| record.owner_pid)
            .collect();
        if !dropped.is_empty() {
            let _ = registry.drop_program_resume_records(terminal_id, &dropped);
        }
        drop(registry);
        self.note_program_resume_records(terminal_id, chosen.is_some());
        chosen
    }

    /// Mark the record of `owner_pid` as being resumed: a resume that never
    /// reports is dropped at the next restore.
    pub(in crate::mux) fn mark_program_resuming(&self, terminal_id: &str, owner_pid: u32) {
        let marked = self
            .workspace_registry
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .mark_program_resume_resuming(terminal_id, owner_pid);
        if let Err(error) = marked {
            eprintln!(
                "cmux-tui: terminal {terminal_id}: could not mark a program resume: {error:#}"
            );
        }
    }
}

struct Owner {
    start: Option<u64>,
    ppid: Option<u32>,
}

/// The owner checks of a verified report: not pid 0 or 1, the daemon's own
/// user, and the pane's first process or one of its descendants. A process
/// already gone cannot be checked further: it counts as exited only when it
/// already owns a record of the pane (`known`: checked while it lived, its
/// last report read after it ended); a gone pid the pane never had (a stale
/// or made-up one) is rejected.
fn accepted_owner(pid: u32, first: u32, known: bool) -> Result<Owner, &'static str> {
    if pid <= 1 {
        return Err("owner is not in the pane");
    }
    let gone = if known { Ok(Owner { start: None, ppid: None }) } else { Err("owner is gone") };
    let Some(start) = crate::process_resources::process_start(pid) else { return gone };
    let uid = crate::process_resources::process_uid(pid);
    let ppid = crate::process_resources::parent_process(pid);
    let descends = crate::program_resume::descends_from(pid, first);
    // A process that ended (or was reaped) while it was read fails the reads
    // above without being anyone else's: it counts as exited.
    if crate::process_resources::process_start(pid) != Some(start) {
        return gone;
    }
    if uid != crate::program_resume::own_uid() {
        return Err("owner runs as another user");
    }
    if !descends {
        return Err("owner is not in the pane");
    }
    Ok(Owner { start: Some(start.0), ppid })
}
