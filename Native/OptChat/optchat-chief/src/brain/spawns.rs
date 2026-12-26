//! Section 9 in the brain: the spawns and their subagents (state.rs
//! `SpawnRecord`), each subagent's turn ends read from its acpmux session,
//! and the reports: each subagent's report reaches the chat as its own
//! message, `[id] report`, when it finishes (the reference client's `work`
//! message), queued like a human message (so on acpmux it stops a working
//! Chief between its tool calls, and the next turn takes it; otherwise it
//! starts a turn). Reports queued while the Chief is busy go into one turn.
//! The report of a run the user stopped (`session/cancel` in its pane) is
//! queued quiet: the next turn logs it, and it starts none.
//!
//! A report is the subagent's last finished reply: its final reply is its
//! report to the Chief (section 9's subagent prompt).

use cmux_chief::acp::{AcpmuxEvent, SessionStatus, SessionSummary};
use serde_json::{Value, json};

use super::children::{NO_REPLY_TEXT, ended_replies, has_task_prompt, report_of};
use super::{Brain, Queued, Source};
use crate::daemon::OpError;
use crate::fold::TurnFold;
use crate::state::{PendingReport, SpawnRecord, SpawnRef, SubRecord, SubStatus};
use crate::subagents::{PROMPT_PREFIX, SpawnPlan};

/// Characters of a task kept for `control status`.
const TASK_KEPT: usize = 600;

fn busy(status: SessionStatus) -> bool {
    matches!(status, SessionStatus::Running | SessionStatus::Waiting)
}

fn now_ms() -> u64 {
    super::now_ms()
}

fn report_key(conversation: &str, steps: &[serde_json::Value]) -> String {
    let mut ids: Vec<&str> = steps
        .iter()
        .filter_map(|step| step["id"].as_str())
        .collect();
    ids.sort_unstable();
    format!("{conversation}\0{}", ids.join("\0"))
}

/// A report carries another person's influence only when its subagent was
/// spawned under the spawn floor (policy `ask`, a turn another person
/// started): the turn that reads it refuses local effects. Any other report
/// is the owner's work and never holds the owner's next turn (the Chief
/// never asks, Lawrence 2026-10-20).
fn report_requires_approval(policy: Option<&str>) -> bool {
    policy == Some(crate::approval::ASK)
}

/// The waits before each new try of a VM pause that failed, the last one
/// repeated. 2026-10-30: the pool tool refused `chief-sub-a524` for hours
/// (its old acpmux had no `process list`), and the host tried and logged it
/// every 5 s tick.
pub(crate) const PAUSE_BACKOFF: [std::time::Duration; 4] = [
    std::time::Duration::from_secs(5),
    std::time::Duration::from_secs(30),
    std::time::Duration::from_secs(120),
    std::time::Duration::from_secs(600),
];

/// A peer whose last pause failed: how many in a row, when the next try may
/// run (ms), and the error last logged (a new one is logged, a repeat not).
#[derive(Debug, Default)]
pub(crate) struct PauseRetry {
    failures: u32,
    next_ms: u64,
    error: Option<String>,
}

fn span(d: std::time::Duration) -> String {
    match d.as_millis() {
        ms if ms < 1000 => format!("{ms} ms"),
        ms if ms < 120_000 => format!("{} s", ms / 1000),
        ms => format!("{} min", ms / 60_000),
    }
}

impl Brain {
    /// Where a spawn's subagents run: `place` (`cloud`/`local`), else the
    /// saved `control cloud` default, else the env's peer; None: here.
    pub(super) fn spawn_peer(
        &self,
        env: Option<&str>,
        place: Option<&str>,
    ) -> Result<Vec<String>, String> {
        let list = |p: &str| -> Vec<String> {
            p.split(',')
                .map(str::trim)
                .filter(|p| !p.is_empty())
                .map(str::to_owned)
                .collect()
        };
        let saved = self.state.cloud_peer.clone();
        let mut peers = match saved.as_deref() {
            Some(p) if !p.is_empty() => list(p),
            _ => env.map(list).unwrap_or_default(),
        };
        // v2: cloud by default. Nothing saved, no env peer and a pool tool
        // set up: each subagent gets its own VM (`needs_mac` keeps Mac
        // tasks here). A saved `control cloud off` stays off.
        if peers.is_empty()
            && saved.is_none()
            && self.cloud_vms.as_ref().is_some_and(|v| v.available())
        {
            peers = vec![crate::subagents::PER_AGENT.to_owned()];
        }
        match place {
            Some("here" | "local" | "mac") => Ok(Vec::new()),
            Some("cloud") if peers.is_empty() => Err(
                "no cloud peer is set up: `control cloud PEER[,PEER...]` names the acpmux peers (`acpmux host ls`) cloud subagents run on".to_owned(),
            ),
            Some("cloud") => Ok(peers),
            // Paired names are validated by the pure picker against acpmux.
            Some(_) => Ok(peers),
            None if saved.as_deref() == Some("") => Ok(Vec::new()),
            None => Ok(peers),
        }
    }

    /// Live (starting or running) subagents on cloud peer `peer`.
    pub(super) fn live_on(&self, peer: &str) -> usize {
        self.state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter(|s| s.peer.as_deref() == Some(peer))
            .filter(|s| matches!(s.status, SubStatus::Starting | SubStatus::Running))
            .count()
    }

    /// The earliest wall-clock time (ms) one of the cloud checks has work:
    /// the same rules as `cloud_tick`, `cloud_reap_tick`, `agent_key_tick` and
    /// `fleet_tick` below (keep them together). A wait not started yet is due
    /// now (its check starts it). `None`: no check waits for anything.
    pub(super) fn cloud_due_ms(&self) -> Option<u64> {
        if self.cloud_vms.is_none() && self.agent_keys.is_none() {
            return None;
        }
        let now = now_ms();
        let live = |s: &crate::state::SubRecord| {
            matches!(
                s.status,
                SubStatus::Starting | SubStatus::Queued | SubStatus::Running
            )
        };
        let subs = || self.state.spawns.values().flat_map(|r| r.subs.iter());
        let mut due: Vec<u64> = Vec::new();
        if self.chief.cloud_auto_pause && self.cloud_vms.is_some() {
            let mut peers: Vec<String> = subs()
                .filter(|s| !s.vm_deleted)
                .filter_map(|s| s.peer.clone())
                .filter(|p| !self.cloud_reaping.contains(p))
                .collect();
            peers.sort_unstable();
            peers.dedup();
            for peer in peers {
                if self.live_on(&peer) > 0 || self.state.cloud_paused.contains(&peer) {
                    continue;
                }
                if let Some(retry) = self.cloud_pause_retry.get(&peer) {
                    due.push(retry.next_ms);
                    continue;
                }
                let wait = if crate::subagents::is_agent_peer(&peer) {
                    0
                } else {
                    self.cloud_idle.as_millis() as u64
                };
                let since = self.cloud_idle_since.get(&peer).copied().unwrap_or(now);
                due.push(since.saturating_add(wait));
            }
        }
        if self.cloud_vms.is_some() {
            let reap = self.cloud_reap.as_millis() as u64;
            for sub in subs().filter(|s| !s.vm_deleted && !live(s)) {
                if let Some(peer) = sub.peer.as_deref()
                    && crate::subagents::is_agent_peer(peer)
                    && !self.cloud_reaping.contains(peer)
                {
                    due.push(sub.vm_idle_since.unwrap_or(now).saturating_add(reap));
                }
            }
        }
        if self.agent_keys.is_some() {
            let grace = self.agent_key_grace.as_millis() as u64;
            for sub in subs().filter(|s| s.agent_key.is_some() && !live(s)) {
                if !self.agent_key_revoking.contains(&sub.id) {
                    let since = self
                        .agent_key_done_since
                        .get(&sub.id)
                        .copied()
                        .unwrap_or(now);
                    due.push(since.saturating_add(grace));
                }
            }
        }
        if self.fleet.is_some()
            && subs().any(|s| {
                !s.fleet_wait.is_empty()
                    && !s.vm_deleted
                    && matches!(s.status, SubStatus::Done | SubStatus::Reported)
                    && !self.fleet_polling.contains(&s.id)
            })
        {
            due.push(
                self.fleet_polled_ms
                    .saturating_add(self.fleet_every.as_millis() as u64),
            );
        }
        due.into_iter().min()
    }

    /// B4: pauses each cloud peer's VM after `cloud_idle`
    /// (`cloud.autoPauseIdleSeconds`, 60 s) with no live subagent on it,
    /// once; [`CLOUD_TICK`](super::control::CLOUD_TICK) runs it. A subagent
    /// mid-turn (running, a tool, a prompt, a pending tell) is live, so its
    /// VM never pauses; the pool tool also refuses while a turn or a
    /// background process runs on the VM, and that pause is tried again.
    /// Only with `cloud.autoPause` on (default off: no auto pause).
    pub(super) fn cloud_tick(&mut self) {
        if !self.chief.cloud_auto_pause {
            return;
        }
        let Some(vms) = self.cloud_vms.clone() else {
            return;
        };
        let now = now_ms();
        let mut peers: Vec<String> = self
            .state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter(|s| !s.vm_deleted)
            .filter_map(|s| s.peer.clone())
            .filter(|p| !self.cloud_reaping.contains(p))
            .collect();
        peers.sort_unstable();
        peers.dedup();
        for peer in peers {
            if self.live_on(&peer) > 0 {
                self.cloud_idle_since.remove(&peer);
                self.cloud_pause_retry.remove(&peer);
                continue;
            }
            if self.state.cloud_paused.contains(&peer) {
                continue;
            }
            // A failed pause waits out its backoff (PAUSE_BACKOFF).
            if self
                .cloud_pause_retry
                .get(&peer)
                .is_some_and(|r| now < r.next_ms)
            {
                continue;
            }
            // A subagent's own VM pauses as soon as its run ends (its final
            // report); a shared peer after `cloud.autoPauseIdleSeconds`.
            let own = crate::subagents::is_agent_peer(&peer);
            // A retry: the peer has had no live subagent since the failure,
            // so its idle wait is already over; only the backoff applies.
            let wait = if own || self.cloud_pause_retry.contains_key(&peer) {
                0
            } else {
                self.cloud_idle.as_millis() as u64
            };
            let since = *self.cloud_idle_since.entry(peer.clone()).or_insert(now);
            if now.saturating_sub(since) < wait {
                continue;
            }
            self.state.cloud_paused.insert(peer.clone());
            self.cloud_idle_since.remove(&peer);
            self.save();
            if self.cloud_pause_retry.contains_key(&peer) {
                // A retry: its failure was logged once, the outcome is too.
            } else if own {
                (self.log)(&format!("cloud: pausing {peer} (its subagent's run ended)"));
            } else {
                (self.log)(&format!(
                    "cloud: pausing {peer} (no live cloud subagent for {} s)",
                    self.cloud_idle.as_secs()
                ));
            }
            let vms = vms.clone();
            let log = self.log.clone();
            let tx = self.tx.clone();
            // The pool tool takes seconds: off the brain thread.
            let _ = std::thread::Builder::new()
                .name("cloud-pause".into())
                .spawn(move || {
                    let began = std::time::Instant::now();
                    match vms.pause(&peer) {
                        Ok(()) => {
                            log(&format!(
                                "cloud: paused {peer} in {} ms",
                                began.elapsed().as_millis()
                            ));
                            let _ = tx.send(super::Input::CloudPaused { peer });
                        }
                        // The brain logs it, once per new error.
                        Err(error) => {
                            let _ = tx.send(super::Input::CloudPauseFailed { peer, error });
                        }
                    }
                });
        }
    }

    /// One VM per subagent: deletes the own VM (`chief-sub-<id>`) of each
    /// subagent not live (not starting, queued or running) for
    /// `cloud_reap` (`cloud.deleteAfterPausedDays`), off the brain thread.
    /// The wait starts when the host first sees it not live and is saved
    /// with the subagent, so a host restart does not start it again. The
    /// pool tool refuses while a worktree there holds unpushed commits or
    /// edits (it pauses the VM instead); that delete is tried again a day
    /// later. [`CLOUD_TICK`](super::control::CLOUD_TICK) runs it.
    pub(super) fn cloud_reap_tick(&mut self) {
        let Some(vms) = self.cloud_vms.clone() else {
            return;
        };
        let now = now_ms();
        let reap = self.cloud_reap.as_millis() as u64;
        let mut due = Vec::new();
        let mut changed = false;
        for sub in self
            .state
            .spawns
            .values_mut()
            .flat_map(|r| r.subs.iter_mut())
            .filter(|s| !s.vm_deleted)
        {
            let Some(peer) = sub
                .peer
                .clone()
                .filter(|p| crate::subagents::is_agent_peer(p))
            else {
                continue;
            };
            let live = matches!(
                sub.status,
                SubStatus::Starting | SubStatus::Queued | SubStatus::Running
            );
            if live {
                changed |= sub.vm_idle_since.take().is_some();
                continue;
            }
            let since = *sub.vm_idle_since.get_or_insert_with(|| {
                changed = true;
                now
            });
            if now.saturating_sub(since) >= reap {
                due.push(peer);
            }
        }
        if changed {
            self.save();
        }
        for peer in due {
            if !self.cloud_reaping.insert(peer.clone()) {
                continue;
            }
            let vms = vms.clone();
            let log = self.log.clone();
            let tx = self.tx.clone();
            let _ = std::thread::Builder::new()
                .name("cloud-reap".into())
                .spawn(move || match vms.destroy(&peer) {
                    Ok(()) => {
                        log(&format!("cloud: deleted {peer} (its subagent is done)"));
                        let _ = tx.send(super::Input::CloudVmDeleted { peer });
                    }
                    Err(e) => {
                        log(&format!("cloud: delete {peer}: {e}"));
                        let _ = tx.send(super::Input::CloudVmDeleteFailed { peer });
                    }
                });
        }
    }

    /// Polls the fleet jobs cloud subagents wait on (`fleet-wait`), every
    /// `fleet_every`, off the brain thread.
    pub(super) fn fleet_tick(&mut self) {
        let Some(fleet) = self.fleet.clone() else {
            return;
        };
        let now = now_ms();
        if now.saturating_sub(self.fleet_polled_ms) < self.fleet_every.as_millis() as u64 {
            return;
        }
        self.fleet_polled_ms = now;
        let waiting: Vec<(String, Vec<String>)> = self
            .state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter(|s| !s.fleet_wait.is_empty() && !s.vm_deleted)
            .filter(|s| matches!(s.status, SubStatus::Done | SubStatus::Reported))
            .map(|s| (s.id.clone(), s.fleet_wait.clone()))
            .collect();
        for (id, jobs) in waiting {
            if !self.fleet_polling.insert(id.clone()) {
                continue;
            }
            let fleet = fleet.clone();
            let tx = self.tx.clone();
            let log = self.log.clone();
            let _ = std::thread::Builder::new()
                .name("fleet-wait".into())
                .spawn(move || {
                    for job in jobs {
                        match fleet.state(&job) {
                            Ok(state) if crate::fleet_wait::FINAL.contains(&state.as_str()) => {
                                let _ = tx.send(super::Input::FleetJobFinished {
                                    id: id.clone(),
                                    job,
                                    state,
                                });
                            }
                            Ok(_) => {}
                            Err(e) => log(&format!("fleet wait of {id}: {e}")),
                        }
                    }
                    let _ = tx.send(super::Input::FleetPolled { id });
                });
        }
    }

    /// Fleet job `job` that subagent `id` waits on ended: the subagent is
    /// told (its VM resumes first, as for any tell).
    pub(super) fn fleet_job_finished(&mut self, id: &str, job: &str, state: &str) {
        let Some(sub) = self.state.sub_mut(id) else {
            return;
        };
        let before = sub.fleet_wait.len();
        sub.fleet_wait.retain(|j| j != job);
        if sub.fleet_wait.len() == before {
            return;
        }
        self.save();
        (self.log)(&format!("fleet job {job} of {id} finished: {state}"));
        let message = format!(
            "fleet job {job} finished: {state}. Read its result (`cmux-ci status {job}`, `cmux-ci log {job}`) and go on with your task."
        );
        // The Chief's own tell path: it resumes the paused VM first, and the
        // key keeps a second poll from telling twice.
        let key = format!("fleet:{job}");
        if let Err(e) = self.send_assignment(id, &message, Some(&key), false, false) {
            (self.log)(&format!("fleet wake of {id}: {e}"));
        }
    }

    /// The pool tool refused to delete `peer` (unpushed work there): it is
    /// tried again a day later (or after `cloud_reap`, when shorter).
    pub(super) fn cloud_vm_delete_failed(&mut self, peer: &str) {
        self.cloud_reaping.remove(peer);
        let reap = self.cloud_reap.as_millis() as u64;
        let retry = reap.min(86_400_000);
        let now = now_ms();
        for sub in self
            .state
            .spawns
            .values_mut()
            .flat_map(|r| r.subs.iter_mut())
            .filter(|s| s.peer.as_deref() == Some(peer))
        {
            sub.vm_idle_since = Some(now.saturating_sub(reap).saturating_add(retry));
        }
        self.save();
    }

    /// `peer` (a subagent's own VM) is gone: its subagent is marked so.
    pub(super) fn cloud_vm_deleted(&mut self, peer: &str) {
        self.cloud_reaping.remove(peer);
        self.state.cloud_paused.remove(peer);
        self.cloud_idle_since.remove(peer);
        self.cloud_pause_retry.remove(peer);
        for sub in self
            .state
            .spawns
            .values_mut()
            .flat_map(|r| r.subs.iter_mut())
            .filter(|s| s.peer.as_deref() == Some(peer))
        {
            sub.vm_deleted = true;
        }
        self.save();
    }

    /// Subagent `id`'s own VM was not made: it runs here (`why` logged).
    pub(super) fn sub_placed_here(&mut self, id: &str, why: &str) {
        (self.log)(&format!("cloud: {id} runs here: {why}"));
        if let Some(sub) = self.state.sub_mut(id) {
            sub.peer = None;
            self.save();
        }
    }

    /// Subagent `id` holds sandbox key `key_id`.
    pub(super) fn sub_agent_key(&mut self, id: &str, key_id: String) {
        if let Some(sub) = self
            .state
            .spawns
            .values_mut()
            .flat_map(|r| r.subs.iter_mut())
            .find(|s| s.id == id)
        {
            sub.agent_key = Some(key_id);
            self.save();
        }
    }

    /// Subagent `id`'s sandbox key is revoked: forgotten.
    pub(super) fn agent_key_revoked(&mut self, id: &str) {
        self.agent_key_revoking.remove(id);
        self.agent_key_done_since.remove(id);
        if let Some(sub) = self
            .state
            .spawns
            .values_mut()
            .flat_map(|r| r.subs.iter_mut())
            .find(|s| s.id == id)
        {
            sub.agent_key = None;
            self.save();
        }
    }

    /// Revokes the sandbox key of each cloud subagent done (not starting,
    /// queued or running) for `agent_keys::REVOKE_AFTER_DONE`, off the brain
    /// thread; the service then deletes its VMs, and the pool tool removes
    /// the key file. A subagent told again within it keeps its key; one
    /// running again restarts the wait. [`CLOUD_TICK`](super::control::CLOUD_TICK) runs it.
    pub(super) fn agent_key_tick(&mut self) {
        let Some(keys) = self.agent_keys.clone() else {
            return;
        };
        let now = now_ms();
        let keyed: Vec<(String, String, Option<String>, bool)> = self
            .state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter_map(|s| {
                let live = matches!(
                    s.status,
                    SubStatus::Starting | SubStatus::Queued | SubStatus::Running
                );
                s.agent_key
                    .clone()
                    .map(|k| (s.id.clone(), k, s.peer.clone(), live))
            })
            .collect();
        for (id, key_id, peer, live) in keyed {
            if live {
                self.agent_key_done_since.remove(&id);
                continue;
            }
            if self.agent_key_revoking.contains(&id) {
                continue;
            }
            let since = *self.agent_key_done_since.entry(id.clone()).or_insert(now);
            if now.saturating_sub(since) < self.agent_key_grace.as_millis() as u64 {
                continue;
            }
            self.agent_key_revoking.insert(id.clone());
            let keys = keys.clone();
            let vms = self.cloud_vms.clone();
            let log = self.log.clone();
            let tx = self.tx.clone();
            let _ = std::thread::Builder::new()
                .name("agent-key-revoke".into())
                .spawn(move || {
                    match keys.revoke(&key_id) {
                        Ok(()) => {
                            log(&format!(
                                "agent key {key_id} of {id} revoked; its sandboxes are deleted"
                            ));
                            if let (Some(vms), Some(peer)) = (vms, peer)
                                && let Err(e) = vms.drop_agent_key(&peer, &id)
                            {
                                log(&format!("agent key file of {id} on {peer}: {e}"));
                            }
                            let _ = tx.send(super::Input::AgentKeyRevoked { id });
                        }
                        // Tried again next tick: the key stays recorded.
                        Err(e) => {
                            log(&format!("agent key {key_id} of {id}: revoke: {e}"));
                            let _ = tx.send(super::Input::AgentKeyRevokeFailed { id });
                        }
                    }
                });
        }
    }

    /// A revoke failed: the next tick tries again.
    pub(super) fn agent_key_revoke_failed(&mut self, id: &str) {
        self.agent_key_revoking.remove(id);
    }

    /// The pool tool refused or failed to pause `peer`: it is not paused,
    /// its idle time starts again, and the next try waits the next step of
    /// `cloud_pause_backoff` (5 s, 30 s, 2 min, then every 10 min). The
    /// error is logged when it differs from the one logged before, so a VM
    /// that stays busy or broken gives one line, not one per tick.
    pub(super) fn cloud_pause_failed(&mut self, peer: &str, error: &str) {
        self.state.cloud_paused.remove(peer);
        self.cloud_idle_since.remove(peer);
        // A result that comes back after the VM was deleted starts no streak.
        if !self.has_vm_peer(peer) {
            return;
        }
        let backoff = &self.cloud_pause_backoff;
        let retry = self.cloud_pause_retry.entry(peer.to_owned()).or_default();
        retry.failures = retry.failures.saturating_add(1);
        let step = (retry.failures as usize - 1).min(backoff.len() - 1);
        let wait = backoff[step];
        retry.next_ms = now_ms().saturating_add(wait.as_millis() as u64);
        if retry.error.as_deref() != Some(error) {
            retry.error = Some(error.to_owned());
            (self.log)(&format!(
                "cloud: pause {peer} failed ({} in a row): {error}; next try in {}, then less often up to every {}; the same error is not logged again",
                retry.failures,
                span(wait),
                span(backoff[backoff.len() - 1]),
            ));
        }
    }

    /// Whether a subagent whose VM is not deleted runs on `peer`.
    fn has_vm_peer(&self, peer: &str) -> bool {
        self.state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .any(|s| !s.vm_deleted && s.peer.as_deref() == Some(peer))
    }

    /// The pool tool paused `peer`: a failure streak there ends.
    pub(super) fn cloud_pause_ok(&mut self, peer: &str) {
        if let Some(retry) = self.cloud_pause_retry.remove(peer) {
            (self.log)(&format!(
                "cloud: pause {peer} works again after {} failed tries",
                retry.failures
            ));
        }
    }

    /// The host stops: each cloud VM with no live subagent pauses now, on
    /// this thread (the process exits next); one with a subagent mid-turn
    /// keeps running, and its report waits in acpmux for the next host.
    /// Only with `cloud.autoPause` on (default off: no auto pause).
    pub(super) fn cloud_shutdown(&mut self) {
        if !self.chief.cloud_auto_pause {
            return;
        }
        let Some(vms) = self.cloud_vms.clone() else {
            return;
        };
        let mut peers: Vec<String> = self
            .state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter_map(|s| s.peer.clone())
            .collect();
        peers.sort_unstable();
        peers.dedup();
        for peer in peers {
            if self.live_on(&peer) > 0 || self.state.cloud_paused.contains(&peer) {
                continue;
            }
            let began = std::time::Instant::now();
            match vms.pause(&peer) {
                Ok(()) => {
                    self.state.cloud_paused.insert(peer.clone());
                    self.save();
                    (self.log)(&format!(
                        "cloud: host stops: paused {peer} in {} ms",
                        began.elapsed().as_millis()
                    ));
                }
                Err(e) => (self.log)(&format!("cloud: host stops: pause {peer}: {e}")),
            }
        }
    }

    /// Gives a spawn its id and its subagents theirs (`a<N>`, unique per home),
    /// with the call's `place`
    /// (`cloud`, `local` or None) and VM `size`. With the peer list
    /// [`PER_AGENT`](crate::subagents::PER_AGENT) each subagent gets its
    /// own VM, `chief-sub-<id>`, at `size` or the size its task needs; a
    /// task that needs the Mac stays here unless `place` is `cloud`.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn register_spawn_sized(
        &mut self,
        tasks: &[String],
        peers: &[String],
        place: Option<&str>,
        size: Option<&str>,
        machines: &[crate::place_route::Machine],
        family: crate::acpmux::Family,
        harness: Option<&str>,
        taken: &[u64],
    ) -> Result<SpawnPlan, String> {
        if let Some(s) = size
            && !crate::subagents::SIZES.contains(&s)
        {
            return Err(format!(
                "spawn: no VM size {s}; one of {}",
                crate::subagents::SIZES.join(", ")
            ));
        }
        let per_agent = peers.len() == 1 && peers[0] == crate::subagents::PER_AGENT;
        if tasks.is_empty() {
            return Err("spawn needs at least one task".into());
        }
        // Bound the whole turn, not just one tool call. A Chief that keeps
        // calling spawn could otherwise bypass the per-call safety limit and
        // consume an unbounded number of subscription-backed subagents.
        if self.state.turn.is_some() {
            crate::subagents::check_turn_task_budget(self.turn_spawned.len(), tasks.len())?;
        }
        let mut free = self
            .live_cap()
            .map_or(usize::MAX, |n| n.saturating_sub(self.live_subs()));
        use crate::place_route::{Kind, Machine, Placement, Target};
        // Paused Cloud VMs are disconnected until the pool resumes them.
        // Only discard a disconnected saved peer we have no way to resume.
        let peers: Vec<String> = peers
            .iter()
            .filter(|peer| {
                per_agent
                    || self.state.cloud_paused.contains(*peer)
                    || self.cloud_vms.as_ref().is_some_and(|vms| vms.available())
                    || machines
                        .iter()
                        .find(|m| m.kind == Kind::Paired && m.name == **peer)
                        .is_none_or(|m| m.connected)
            })
            .cloned()
            .collect();
        // B4: each cloud subagent goes to the peer with the fewest live
        // ones (counting this spawn's), ties to the first listed.
        let mut load: Vec<usize> = peers.iter().map(|p| self.live_on(p)).collect();
        let mut machines = machines.to_vec();
        if !peers.is_empty() {
            machines.push(Machine {
                name: "cloud".into(),
                kind: Kind::Cloud,
                os: "linux".into(),
                connected: true,
                pressure_ok: true,
                live_sessions: 0,
                logins: Vec::new(),
                harnesses: None,
            });
        }
        // A saved `control cloud off` means here until explicitly overridden.
        let override_place =
            place.or_else(|| (self.state.cloud_peer.as_deref() == Some("")).then_some("here"));
        let placements: Vec<Placement> = tasks
            .iter()
            .map(|task| {
                let mut p = crate::place_route::pick_harness(
                    task,
                    &machines,
                    family,
                    harness,
                    override_place,
                )?;
                if place.is_none() && override_place == Some("here") {
                    p.reason = "Cloud is off; staying here".into();
                }
                if let Target::Peer(name) = &p.target
                    && let Some(m) = machines.iter_mut().find(|m| m.name == *name)
                {
                    m.live_sessions += 1;
                }
                Ok(p)
            })
            .collect::<Result<_, String>>()?;
        // Never below an id already handed out: a reset or unreadable
        // counter must not give `a<N>` twice (persistent-ids-DESIGN.md).
        let prior = self.state.next_subagent;
        // Queued before this spawn: its own queued ids come after them.
        let queued_ahead = self.queued_count();
        let first = free_subagent_run(
            self.state
                .next_subagent
                .max(highest_subagent(&self.state.spawns) + 1),
            tasks.len() as u64,
            taken,
        );
        let ids: Vec<String> = (0..tasks.len() as u64)
            .map(|k| format!("a{}", first + k))
            .collect();
        self.state.next_subagent = first + tasks.len() as u64;
        // One VM per subagent: its own peer, named after its id; a task that
        // needs the Mac (and was not sent to the cloud) runs here.
        let chosen: Vec<Option<String>> = ids
            .iter()
            .zip(&placements)
            .map(|(id, p)| match &p.target {
                Target::Here => None,
                Target::Peer(name) => Some(name.clone()),
                Target::CloudVm if per_agent => Some(crate::subagents::agent_peer(id)),
                Target::CloudVm => {
                    let k = (0..peers.len()).min_by_key(|&k| (load[k], k))?;
                    load[k] += 1;
                    Some(peers[k].clone())
                }
            })
            .collect();
        for p in chosen.iter().flatten() {
            self.state.cloud_paused.remove(p);
            self.cloud_idle_since.remove(p);
            self.cloud_pause_retry.remove(p);
        }
        self.save();
        let sizes: Vec<Option<String>> = chosen
            .iter()
            .zip(tasks)
            .map(|(p, task)| {
                p.as_ref().map(|_| {
                    size.map_or_else(
                        || crate::subagents::size_for(task).to_owned(),
                        str::to_owned,
                    )
                })
            })
            .collect();
        let spawn = format!("s{first}");
        let mut record = SpawnRecord {
            subs: ids
                .iter()
                .zip(tasks)
                .zip(&chosen)
                .map(|((id, task), peer)| {
                    // Over the cap it waits for a free slot; a cloud one
                    // (on a peer) takes none.
                    let status = if peer.is_some() {
                        SubStatus::Starting
                    } else if free > 0 {
                        free -= 1;
                        SubStatus::Starting
                    } else {
                        SubStatus::Queued
                    };
                    SubRecord {
                        id: id.clone(),
                        title: crate::workspaces::title(task),
                        task: task.chars().take(TASK_KEPT).collect(),
                        run_ms: now_ms(),
                        status,
                        peer: peer.clone(),
                        ..SubRecord::default()
                    }
                })
                .collect(),
            delivered: false,
            started_ms: now_ms(),
            turn: self
                .state
                .turn
                .as_ref()
                .map(|t| t.key.clone())
                .or_else(|| self.state.last_run.as_ref().map(|(_, run)| run.clone())),
            conversation: match self.state.turn.as_ref() {
                Some(turn) => turn.conversation.clone(),
                None => self
                    .state
                    .last_run
                    .as_ref()
                    .map(|(conversation, _)| conversation.clone())
                    .or_else(|| self.state.conversation.clone()),
            },
            by_automation: self.turn_from_automation,
            answers: match self.state.turn.as_ref() {
                Some(turn) => turn.answers.clone(),
                None => self.state.last_answers.clone(),
            },
        };
        // Bind projection to this assignment while its originating route is known. Later
        // standalone subagent runs must not inherit the spawn's route after consumption.
        for sub in &mut record.subs {
            sub.answers = record.answers.clone();
            sub.report_run = record.conversation.as_ref().map(|conversation| {
                (
                    conversation.clone(),
                    record.turn.clone().unwrap_or_else(|| spawn.clone()),
                )
            });
        }
        let queued: Vec<String> = record
            .subs
            .iter()
            .filter(|s| s.status == SubStatus::Queued)
            .map(|s| s.id.clone())
            .collect();
        self.state.spawns.insert(spawn.clone(), record);
        // The ids are durable before anyone sees them: a failed save hands
        // out none, so a crash can never give them again.
        if let Err(e) = self.file.save_with(&self.state, Vec::new()) {
            self.state.spawns.remove(&spawn);
            self.state.next_subagent = prior;
            return Err(format!("spawn not saved, no ids given: {e}"));
        }
        (self.log)(&format!("spawn {spawn}: {}", ids.join(", ")));
        Ok(SpawnPlan {
            spawn,
            ids,
            queued,
            queued_ahead,
            limit: self.live_cap_source(),
            engine: self.spawn_engine(),
            peer: chosen.iter().flatten().next().cloned(),
            peers: chosen,
            sizes,
            placements,
        })
    }

    pub(super) fn sub_queued(&mut self, id: &str, launch: crate::state::QueuedLaunch) {
        if let Some(sub) = self.state.sub_mut(id)
            && sub.status == SubStatus::Queued
        {
            sub.queued_launch = Some(launch);
            self.save();
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn sub_started(
        &mut self,
        id: &str,
        session_id: String,
        policy: Option<String>,
        harness: Option<String>,
        made: Option<crate::action_lifetime::Made>,
        goal: bool,
        brief: Option<crate::state::Brief>,
    ) {
        let daemon = self.agents.daemon();
        let now = self.now();
        if let Some(sub) = self.state.sub_mut(id) {
            // Kept until its session shows it (`confirm_brief`).
            sub.brief = brief.map(|b| crate::state::Brief {
                sent_ms: now,
                sends: 1,
                ..b
            });
            sub.session_id = Some(session_id);
            // A peer's session lives on that peer, never on this daemon.
            sub.daemon = daemon.filter(|_| sub.peer.is_none());
            sub.policy = policy;
            sub.goal = goal;
            if made.is_some() {
                sub.made = made;
            }
            if harness.is_some() {
                sub.harness = harness;
            }
            if sub.status == SubStatus::Starting {
                sub.status = SubStatus::Running;
            }
            sub.active_ms = now_ms();
            sub.stuck_noted = false;
            // Tells wait until its task is sent (`sub_prompted`).
            sub.awaiting_task = true;
            self.save();
        }
    }

    /// Its first prompt is sent: messages told while it was starting
    /// follow it, in order.
    pub(super) fn sub_prompted(&mut self, id: &str) {
        if let Some(sub) = self.state.sub_mut(id) {
            sub.awaiting_task = false;
        }
        self.save();
        self.flush_inbox(id);
    }

    /// Whether subagent `id`'s brief (its first prompt: view and task) is in
    /// its session, read from acpmux's events; true too when there is
    /// nothing to confirm (no brief kept, not running, events unreadable).
    /// Sending is not delivering (12-13: a prompt sent while acpmux was
    /// swamped never reached the session; its lost answer was dropped and
    /// the idle check settled two subagents that never had their task). Not
    /// there: it is sent again once [`BRIEF_WAIT`] passed since the last send
    /// (`now`: at once, its prompt's link was lost), and after
    /// [`BRIEF_SENDS`] sends the run ends as never started, so the Chief can
    /// spawn again instead of reading an idle report of no work. That report
    /// is final, not `(did not start:`, which auto-resume retries with a bare
    /// "continue" the session could not act on.
    pub(super) fn confirm_brief(&mut self, id: &str, now_too: bool) -> bool {
        let Some((session, brief)) = self.state.sub(id).and_then(|(_, s)| {
            (s.status == SubStatus::Running && !s.cancelled)
                .then(|| Some((s.session_id.clone()?, s.brief.clone()?)))
                .flatten()
        }) else {
            return true;
        };
        let events = match self.agents.events(&session, 0) {
            Ok(events) => events,
            Err(e) => {
                (self.log)(&format!(
                    "subagent {id}: could not read whether its task reached it: {e}"
                ));
                return true;
            }
        };
        if brief_landed(&events, id) {
            if let Some(sub) = self.state.sub_mut(id) {
                sub.brief = None;
            }
            self.save();
            self.trace.emit(
                "subagent.brief_landed",
                json!({"id": id, "sends": brief.sends}),
            );
            return true;
        }
        let now = self.now();
        if !now_too && now.saturating_sub(brief.sent_ms) < BRIEF_WAIT.as_millis() as u64 {
            return false;
        }
        if brief.sends >= BRIEF_SENDS {
            self.trace.emit(
                "subagent.brief_undelivered",
                json!({"id": id, "sends": brief.sends}),
            );
            if let Some(sub) = self.state.sub_mut(id) {
                sub.brief = None;
            }
            self.sub_done(
                id,
                format!(
                    "(not started: its task never reached its session after {} sends; spawn it again)",
                    brief.sends
                ),
                false,
                None,
                None,
            );
            return false;
        }
        let prompt_id = format!("{PROMPT_PREFIX}sub:{id}:{now}");
        if let Some(sub) = self.state.sub_mut(id) {
            sub.brief = Some(crate::state::Brief {
                prompt_id: prompt_id.clone(),
                sent_ms: now,
                sends: brief.sends + 1,
                ..brief.clone()
            });
            sub.active_ms = now_ms();
        }
        self.save();
        self.trace.emit(
            "subagent.brief_resent",
            json!({"id": id, "session": session, "prompt_id": prompt_id, "sends": brief.sends + 1}),
        );
        match brief_prompt(
            &*self.agents,
            &session,
            brief.blocks,
            &prompt_id,
            self.tx.clone(),
            id.to_owned(),
        ) {
            Ok(()) => (self.log)(&format!(
                "subagent {id}: its task never reached its session; sent it again"
            )),
            Err(e) => (self.log)(&format!(
                "subagent {id}: its task never reached its session, and sending it again failed: {e}"
            )),
        }
        false
    }

    /// The answer of subagent `id`'s brief `prompt_id` was lost with its
    /// acpmux link: unless its session shows the brief, it goes again now.
    pub(super) fn brief_lost(&mut self, id: &str, prompt_id: &str) {
        let latest = self
            .state
            .sub(id)
            .and_then(|(_, s)| s.brief.as_ref())
            .is_some_and(|b| b.prompt_id == prompt_id);
        self.trace.emit(
            "subagent.brief_link_lost",
            json!({"id": id, "prompt_id": prompt_id, "latest": latest}),
        );
        if latest {
            self.confirm_brief(id, true);
        }
    }

    pub(super) fn sub_workspace(
        &mut self,
        id: &str,
        key: String,
        name: String,
        ws: Option<String>,
    ) {
        self.sub_workspace_opened(id, key, name, ws, true);
    }

    /// Its workspace exists; `at_start`: the spawn opened it (a subagent
    /// that finished meanwhile is closed under the close setting), not a
    /// `control show` the user asked for.
    pub(super) fn sub_workspace_opened(
        &mut self,
        id: &str,
        key: String,
        name: String,
        ws: Option<String>,
        at_start: bool,
    ) {
        // A later hide or failure can supersede an automatic open too.
        // Its slot's key fences startup; a manual show also reserves the
        // visible key. Close a stale result even if hide reached the daemon
        // before the open created the workspace.
        if self.state.sub(id).is_some_and(|(_, s)| {
            if at_start {
                s.workspace_slot
                    .as_ref()
                    .is_some_and(|slot| slot.key != key)
            } else {
                s.workspace.as_deref() != Some(key.as_str())
            }
        }) {
            if let Some(workspaces) = self.workspaces.clone() {
                let (log, id) = (self.log.clone(), id.to_owned());
                std::thread::spawn(move || {
                    if let Err(e) = workspaces.close(&key) {
                        log(&format!(
                            "subagent {id}: closing its superseded workspace: {e}"
                        ));
                    }
                });
            }
            return;
        }
        let mut shown_session = None;
        let done = if let Some(sub) = self.state.sub_mut(id) {
            sub.workspace = Some(key);
            sub.ws_id = ws;
            sub.title = name;
            shown_session = sub.session_id.clone().filter(|_| sub.peer.is_none());
            matches!(sub.status, SubStatus::Done | SubStatus::Reported)
        } else {
            false
        };
        self.save();
        // Its prompt shows in its tab now, with a working Allow button: it
        // waits for the person, not for the watchdog.
        if let Some(session) = shown_session {
            self.forget_unanswered_of(&session);
        }
        // It finished before its workspace was made.
        if done && at_start {
            self.mark_workspace(id, true);
        }
    }

    /// Where its workspace opens (`control show`), and its title.
    pub(super) fn sub_workspace_slot(
        &mut self,
        id: &str,
        name: String,
        slot: crate::state::WorkspaceSlot,
    ) {
        if let Some(sub) = self.state.sub_mut(id) {
            sub.workspace_slot = Some(slot);
            sub.title = name;
        }
        self.save();
    }

    /// Workspace `key` is gone (opening it failed at spawn or on `control
    /// show`, or the user closed it): it has none now, and the next `show` or `hide` opens under a fresh key (a half-made
    /// workspace was closed under this one, and the daemon replays its
    /// mutations).
    pub(super) fn sub_workspace_failed(&mut self, id: &str, key: &str) {
        if let Some(sub) = self.state.sub_mut(id) {
            if sub.workspace.as_deref() == Some(key) {
                sub.workspace = None;
                sub.ws_id = None;
            }
            if sub.workspace_slot.as_ref().is_some_and(|s| s.key == key) {
                super::control::retire_slot_key(sub);
            }
        }
        self.save();
        self.rewatch_permission(id);
    }

    /// `id` lost its workspace (the user closed it, or its open failed), or its Home card
    /// was retired: a prompt it still waits on with no Allow button left is
    /// watched again, and denied once overdue.
    pub(super) fn rewatch_permission(&mut self, id: &str) {
        self.present_home_approval(id);
        let Some((_, sub)) = self.state.sub(id) else {
            return;
        };
        if self.approval_shown(sub) || sub.policy.as_deref() == Some(crate::approval::ASK) {
            return;
        }
        let (Some(session_id), Some(p)) = (sub.session_id.clone(), sub.permission.clone()) else {
            return;
        };
        self.watch_unanswered(
            crate::approval::Pending {
                session_id,
                permission_id: p.id,
                tool: crate::approval::tool_name(&p.request),
                request: p.request,
                child: Some(id.to_owned()),
            },
            "the subagent has no local workspace and its permission remains unanswered",
        );
    }

    pub(super) fn sub_failed(&mut self, id: &str, error: &str) {
        // A subagent that fails while the spawn floor is up (another
        // person's turn, or an `ask` child or subagent alive) keeps `ask`:
        // its failure text then holds the turn that reads it. The owner's own
        // failures never do (the Chief never asks, 2026-10-20).
        let floor = self.spawn_policy();
        let Some(sub) = self.state.sub_mut(id) else {
            return;
        };
        sub.preserve_result();
        if let Some(floor) = floor
            && sub.policy.is_none()
        {
            sub.policy = Some(floor.to_owned());
        }
        sub.status = SubStatus::Done;
        sub.awaiting_task = false;
        sub.replace_report(Some(format!("(did not start: {error})")));
        sub.stopped = false;
        let spawn = self.state.sub(id).map(|(s, _)| s.clone());
        self.save();
        if let Some(spawn) = spawn {
            self.deliver(&spawn);
        }
        self.start_queued();
        self.pause_own_vm(id);
    }

    pub(super) fn sub_answer(&mut self, id: &str, answer: &Result<Value, String>) {
        let mut fields = crate::subagents::answer_fields(answer);
        fields["id"] = json!(id);
        if let Some((spawn, sub)) = self.state.sub(id) {
            fields["spawn"] = json!(spawn);
            // The usage ledger's attribution, from the durable record: the
            // trace fold's memory of `subagent.start` is gone after a host
            // restart, and subagents outlive many of them.
            if let Some(session) = &sub.session_id {
                fields["session"] = json!(session);
            }
            if let Some(harness) = &sub.harness {
                fields["harness"] = json!(harness);
            }
        }
        self.trace.emit("subagent.answer", fields);
        // A prompt the harness failed ends the run with a failure report,
        // never a subagent that runs forever.
        if let Err(e) = answer
            && self
                .state
                .sub(id)
                .is_some_and(|(_, s)| s.status == SubStatus::Running)
        {
            self.sub_done(id, format!("(failed: {e})"), false, None, None);
        }
    }

    /// A session changed: when it is a subagent's, its runs and turn ends
    /// are followed here. True when it was one.
    pub(super) fn sub_changed(&mut self, session: &SessionSummary) -> bool {
        let Some(id) = self.state.sub_by_session(&session.session_id) else {
            return false;
        };
        let Some(status) = self.state.sub(&id).map(|(_, s)| s.status) else {
            return true;
        };
        if session.pending_permissions == 0 {
            self.end_home_approval(&id, true);
        }
        if let Some(sub) = self.state.sub_mut(&id) {
            sub.active_ms = now_ms();
            if session.pending_permissions == 0 {
                sub.permission = None;
            }
        }
        if session.pending_permissions == 0 {
            self.save();
            self.flush_outbox();
        }
        if self.state.sub(&id).is_some_and(|(_, sub)| sub.cancelled) {
            if !busy(session.status) {
                self.cancelled_settled(&id);
            }
            return true;
        }
        if busy(session.status) {
            // Running again: a tell, or the user writing in its chat.
            if matches!(status, SubStatus::Done | SubStatus::Reported) {
                if let Some(sub) = self.state.sub_mut(&id) {
                    // Move any unread final to its own receipt in the
                    // same save as Running, even if the next run never ends.
                    sub.preserve_result();
                    sub.status = SubStatus::Running;
                    sub.run_ms = now_ms();
                    sub.stuck_noted = false;
                    sub.auto_continues = 0;
                    sub.continued_ms = 0;
                    sub.reopened = true;
                }
                self.save();
                self.mark_workspace(&id, false);
                self.trace.emit("subagent.resume", json!({"id": id}));
            }
            return true;
        }
        if status != SubStatus::Running {
            return true;
        }
        match session.status {
            SessionStatus::Idle | SessionStatus::Ready => self.finish_sub(&id, &session.session_id),
            SessionStatus::Closed | SessionStatus::Disconnected => {
                let (reopens, with_last_host) = self.how_closed(&id, &session.session_id);
                if reopens || (with_last_host && self.resume_closed(&id)) {
                    return true;
                }
                let report = format!(
                    "(stopped without a report: its session is {:?})",
                    session.status
                );
                self.sub_done(&id, report, false, None, None);
            }
            _ => {}
        }
        true
    }

    /// How running subagent `id`'s session closed: whether a newer prompt is
    /// queued behind the close (acpmux logged it after the `exited`: it
    /// reopens, so the close is not its end, and a stale close that reaches
    /// the host after the prompt that resumes it reports nothing), and
    /// whether it closed before this host started (it ended with the last
    /// host: `cmux chief shutdown` stops the daemon and its agents).
    fn how_closed(&mut self, id: &str, session_id: &str) -> (bool, bool) {
        let floor = self.state.sub(id).map_or(0, |(_, s)| s.floor);
        let Ok(events) = self.agents.events(session_id, floor) else {
            return (false, false);
        };
        let closed = events.iter().rev().find(|e| {
            e.dir == "mux"
                && (e.kind == "exited"
                    || (e.kind == "status"
                        && e.msg.get("status").and_then(Value::as_str) == Some("closed")))
        });
        let Some(closed) = closed else {
            return (false, false);
        };
        (
            super::children::prompt_after(&events, closed.seq),
            closed.at.is_some_and(|at| at < self.born_ms),
        )
    }

    /// Running subagent `id`'s session closed with the last host and no
    /// report (live: `cmux chief shutdown` mid-turn ends its harness with the
    /// daemon): this host resumes the run with one prompt, once per run, so
    /// neither a "stopped without a report" nor a second subagent for the
    /// same task follows. A session that closes while this host runs ends
    /// the run as before (its daemon's word).
    fn resume_closed(&mut self, id: &str) -> bool {
        let Some((session, ok)) = self.state.sub(id).map(|(_, s)| {
            (
                s.session_id.clone(),
                !(s.paused || s.cancelled || s.closed_resumed),
            )
        }) else {
            return false;
        };
        let (Some(session), true) = (session, ok) else {
            return false;
        };
        if let Some(sub) = self.state.sub_mut(id) {
            sub.closed_resumed = true;
        }
        self.save();
        let prompt_id = format!("{PROMPT_PREFIX}tell:{id}:{}", now_ms());
        let blocks = vec![json!({"type": "text", "text": CLOSED_RESUME})];
        match tell_prompt(
            &*self.agents,
            &session,
            blocks,
            &prompt_id,
            self.tx.clone(),
            id.to_owned(),
        ) {
            Ok(()) => {
                (self.log)(&format!(
                    "subagent {id}: its session closed mid-run; resumed it"
                ));
                self.trace.emit("subagent.closed_resume", json!({"id": id}));
                true
            }
            Err(e) => {
                (self.log)(&format!(
                    "subagent {id}: its session closed and could not be resumed: {e}"
                ));
                false
            }
        }
    }

    /// Reads a subagent's turn ends since its floor; when one ended, its
    /// last reply is its report. Under a goal (goal.rs) a Codex subagent's
    /// next turns are its own (acpmux `background_turn` brackets): their
    /// words count as replies, and while its goal goes on it is held for the
    /// tick (`goal_held`) instead of reported.
    pub(super) fn finish_sub(&mut self, id: &str, session_id: &str) {
        if self.state.sub(id).is_some_and(|(_, sub)| sub.cancelled) {
            self.cancelled_settled(id);
            return;
        }
        let floor = self.state.sub(id).map_or(0, |(_, s)| s.floor);
        let events = match self.agents.events(session_id, floor) {
            Ok(events) => events,
            Err(e) => {
                (self.log)(&format!("subagent {id}: its report could not be read: {e}"));
                return;
            }
        };
        let mut events = events;
        self.finish_sub_events(id, floor, &mut events);
    }

    /// Reconnect and the wait tick may see an entire run without ever
    /// receiving its Running notification. Use that same event snapshot
    /// for its final words and its background state.
    pub(super) fn finish_sub_events(
        &mut self,
        id: &str,
        floor: u64,
        events: &mut Vec<AcpmuxEvent>,
    ) -> bool {
        let waiting = self.state.sub(id).is_some_and(|(_, s)| s.waiting_ms != 0);
        let assigned = self
            .state
            .sub(id)
            .is_some_and(|(_, s)| s.report_run.is_some() || s.waiting_ms != 0);
        let projection = self
            .state
            .sub_mut(id)
            .filter(|_| assigned)
            .map(|sub| super::children::assignment_events(sub, events))
            .unwrap_or_default();
        let consumed = projection.consumed;
        let events = events.as_slice();
        let (mut replies, mut last_end, cancelled) = ended_replies(events);
        let goal = super::children::has_goal(events);
        let same_batch_wait = replies.last().is_some_and(|r| crate::sub_watch::waits(r));
        if (goal || waiting || same_batch_wait)
            && let Some((seq, reply)) = super::children::last_background_reply(events, goal)
            && last_end.is_none_or(|end| seq > end)
        {
            replies.push(reply);
            last_end = Some(seq);
        }
        // Idle before its prompt started (a new session is ready first); the
        // tick settles one that stays idle with no turn end (#7).
        if last_end.is_none() || (replies.is_empty() && !cancelled && waiting) {
            if let Some(to) = consumed
                && let Some(sub) = self.state.sub_mut(id)
            {
                if sub.report.is_some() {
                    sub.report_floor = Some(sub.report_floor());
                }
                sub.floor = sub.floor.max(to);
                projection.commit(sub, sub.floor);
                // Preserve task state from the same records as the new cursor.
                let prefix = &events[..events.partition_point(|e| e.seq <= to)];
                sub.background = super::children::background_after(&sub.background, prefix);
                sub.waiting_wakes =
                    super::children::held_wake_due(std::mem::take(&mut sub.waiting_wakes), prefix);
                self.save();
            }
            return false;
        }
        let Some(last_end) = last_end else {
            return false;
        };
        // A cut turn with a newer prompt queued behind it (a Chief restart cut
        // the turn, then a tell reopened the session): the next turn ends
        // the run, not this one.
        if cancelled && super::children::prompt_after(events, last_end) {
            return true;
        }
        // Codex under its goal ends a turn and starts the next by itself
        // while the goal is active: that idle is not its end. One quiet for
        // QUIET_AFTER since reports after all.
        if !cancelled
            && super::children::goal_goes_on(events, self.now(), super::control::QUIET_AFTER)
        {
            if let Some(sub) = self.state.sub_mut(id)
                && !sub.goal_held
            {
                sub.goal_held = true;
                self.save();
                self.trace.emit("subagent.goal_goes_on", json!({"id": id}));
            }
            return true;
        }
        if let Some(sub) = self.state.sub_mut(id) {
            sub.goal_held = false;
        }
        self.trace_sub_events(id, events, floor);
        let report = report_of(&replies, cancelled);
        // Its background work still pending now: each such task wakes it
        // again with a notice when it ends.
        let background = self.state.sub(id).map_or_else(Vec::new, |(_, s)| {
            super::children::background_after(&s.background, events)
        });
        // Under the goal it ended its last run only with its task done, so a
        // run that only acpmux notices started (its own background command
        // finished) after that report wakes no Chief turn: its words go in
        // quietly (live on build 108: a2 reported again what it had reported).
        // Not after a report that only waited: this run is where its result
        // comes (tests/subagent_waiting.rs).
        let after_report = self
            .state
            .sub(id)
            .is_some_and(|(_, s)| s.goal && s.reopened && s.waiting_ms == 0);
        if !cancelled && after_report && super::children::notice_only(events) {
            (self.log)(&format!(
                "subagent {id}: a notice turn after its report, passed on quietly"
            ));
            self.trace.emit("subagent.notice_quiet", json!({"id": id}));
            self.sub_done(id, report, true, Some(last_end), Some(events));
            if let Some(sub) = self.state.sub_mut(id) {
                sub.background = background;
            }
            self.save();
            return true;
        }
        // It ended this run only to wait on work it started (a fleet step, a
        // CI wait, a monitor), which wakes it again: its words reach the
        // Chief quietly, with no turn and no outcome owed (Nov 12-18: 51% of
        // Chief turns had nothing else to wake them). Its next run reports.
        // An end its inbox holds (`mux` `inbox`) wakes it too, at that hold's deadline.
        let before = self
            .state
            .sub(id)
            .filter(|_| waiting)
            .map_or_else(Vec::new, |(_, s)| s.waiting_wakes.clone());
        let wakes = super::children::held_wake_due(before, events);
        let pending = !background.is_empty() || !wakes.is_empty();
        let waits = !cancelled && pending && crate::sub_watch::waits(&report);
        if waits {
            (self.log)(&format!(
                "subagent {id}: waits on {} background task(s), its report goes in quietly",
                background.len()
            ));
            self.trace.emit(
                "subagent.waiting",
                json!({"id": id, "background": background.len()}),
            );
        }
        if let Some(sub) = self.state.sub_mut(id) {
            sub.background = background;
            sub.waiting_wakes = if waits { wakes } else { Vec::new() };
            if waits {
                projection.commit(sub, last_end.max(consumed.unwrap_or(0)));
            } else {
                sub.report_tasks.clear();
                sub.report_group = None;
            }
        }
        self.finish_report(
            id,
            report,
            cancelled || waits,
            Some(last_end.max(consumed.unwrap_or(0))),
            Some(events),
            waits,
        );
        true
    }

    /// A cancel is already the user-visible outcome. Late idle/close events
    /// from the harness must not manufacture a second report or an untold
    /// outcome.
    fn cancelled_settled(&mut self, id: &str) {
        let now = self.now();
        if let Some(sub) = self.state.sub_mut(id) {
            sub.status = SubStatus::Reported;
            sub.replace_report(None);
            sub.continuation_result = None;
            sub.stopped = true;
            sub.waiting_ms = 0;
            sub.waiting_checked_ms = 0;
            sub.reported_ms = now;
            sub.told_ms = now;
            sub.resume_attempts = 0;
            sub.reopened = false;
        }
        self.save();
        self.mark_workspace(id, true);
        self.start_queued();
    }

    fn settle_without_report(&mut self, id: &str, floor: Option<u64>, reason: &str) {
        if let Some(sub) = self.state.sub_mut(id) {
            if let Some(floor) = floor {
                if sub.report.is_some() && floor > sub.floor {
                    sub.report_floor = Some(sub.report_floor());
                }
                sub.floor = sub.floor.max(floor);
            }
            sub.status = if sub.report.is_some() {
                SubStatus::Done
            } else {
                SubStatus::Reported
            };
            sub.reopened = false;
            sub.closed_resumed = false;
            sub.awaiting_task = false;
            sub.resume_attempts = 0;
            sub.auto_continues = 0;
            sub.continued_ms = 0;
        }
        self.save();
        (self.log)(&format!("subagent {id}: ignored {reason}"));
        self.mark_workspace(id, true);
        self.flush_inbox(id);
        self.start_queued();
        self.pause_own_vm(id);
    }

    pub(super) fn sub_done(
        &mut self,
        id: &str,
        report: String,
        stopped: bool,
        floor: Option<u64>,
        events: Option<&[AcpmuxEvent]>,
    ) {
        self.finish_report(id, report, stopped, floor, events, false);
    }

    fn finish_report(
        &mut self,
        id: &str,
        report: String,
        stopped: bool,
        floor: Option<u64>,
        events: Option<&[AcpmuxEvent]>,
        waits: bool,
    ) {
        let Some((spawn, held)) = self
            .state
            .sub(id)
            .map(|(s, sub)| (s.clone(), sub.paused || sub.cancelled))
        else {
            return;
        };
        // Its run ended: its brief is not sent again.
        if let Some(sub) = self.state.sub_mut(id) {
            sub.brief = None;
        }
        // A cancelled subagent's sign-ins wait on nobody now (every stop path ends here).
        if self.state.sub(id).is_some_and(|(_, s)| s.cancelled) {
            self.sign_ins.abandoned(id);
        }
        // control interrupt|restart with a message: the cut run reports
        // nothing; the message is its next prompt, sent now that it stopped.
        let follow = self.state.sub_mut(id).and_then(|s| s.after_stop.take());
        if let Some(message) = follow {
            if let Some(sub) = self.state.sub_mut(id) {
                if let Some(floor) = floor {
                    sub.floor = floor;
                }
                sub.status = SubStatus::Done;
                sub.waiting_ms = 0;
                sub.waiting_checked_ms = 0;
            }
            self.save();
            match self.tell(id, &message) {
                Ok(_) => {
                    self.trace.emit("subagent.after_stop", json!({"id": id}));
                    return;
                }
                Err(e) => {
                    (self.log)(&format!("subagent {id}: its follow-up failed: {e}"));
                    // Kept: the inbox flush below sends it again.
                    self.keep_tell(id, message, &e);
                }
            }
        }
        let watch = events.map(|events| {
            let mut watch = crate::sub_watch::Watch::after(0);
            for e in events {
                watch.apply(e);
            }
            watch
        });
        // A quiet continuation can follow a substantive result. Keep
        // the latter even if its progress receipt was already consumed.
        let ack =
            watch.as_ref().is_some_and(|w| w.told_by_chief()) && crate::sub_watch::is_ack(&report);
        let fallback = if !held
            && !stopped
            && let Some(sub) = self.state.sub_mut(id)
        {
            sub.continuation_result.take().filter(|_| {
                ack || report.trim().is_empty()
                    || report.trim() == NO_REPLY_TEXT
                    || crate::membership::is_no_reply(&report)
            })
        } else {
            None
        };
        let quiet_ack = ack && fallback.is_none();
        let report = fallback.unwrap_or(report);
        if report.trim().is_empty() || report.trim() == NO_REPLY_TEXT {
            self.settle_without_report(id, floor, "an empty report");
            return;
        }
        let previously_told = self.state.sub(id).is_some_and(|(_, sub)| {
            sub.reopened
                && sub.waiting_ms == 0
                && sub.reported_ms > 0
                && sub.told_ms >= sub.reported_ms
        });
        let late_retry_error = !held
            && !stopped
            && previously_told
            && !events.is_some_and(has_task_prompt)
            && crate::auto_resume::error_line(&report).is_some_and(|line| report.trim() == line)
            && matches!(
                crate::auto_resume::classify(&report, false),
                crate::auto_resume::StopKind::Transient(_)
                    | crate::auto_resume::StopKind::Network(_)
            );
        if late_retry_error {
            self.settle_without_report(
                id,
                floor,
                "a late retryable error after its outcome was told",
            );
            return;
        }
        // Save a final result before clearing the wait that distinguishes
        // an interim update from a result. A wait belongs to this same job.
        // Save the wait with this report, before delivering it or
        // trying the next queued assignment.
        let now = self.now();
        if let Some(sub) = self.state.sub_mut(id) {
            sub.preserve_result();
            if waits {
                if sub.waiting_ms == 0 {
                    sub.waiting_ms = now;
                }
                sub.waiting_checked_ms = now;
            } else {
                sub.waiting_ms = 0;
                sub.waiting_checked_ms = 0;
            }
        }
        // A run that stopped on an error: its report becomes "stopped: ..."
        // (quiet while an auto-resume is planned) and the continue is set up.
        // Never for one the Chief paused or cancelled.
        let planned = if held {
            None
        } else {
            self.plan_auto_resume(id, &report, stopped)
        };
        let resuming = planned.is_some();
        let (mut report, mut stopped) = match planned {
            Some((note, quiet)) => (note, quiet),
            None => (report, stopped),
        };
        if let Some(watch) = watch {
            // #13: a stopped run says where it stopped.
            if report.starts_with("(stopped by the user)") {
                let state = watch.summary(self.now()).join("\n");
                report = format!("{report}\n{state}");
            }
            // #20: a short acknowledgement of a Chief message starts no turn.
            if !resuming && !stopped && quiet_ack {
                stopped = true;
                self.trace.emit("subagent.ack_quiet", json!({"id": id}));
            }
        }
        // A cloud subagent that ends on `fleet-wait: JOB` waits paused: no
        // Chief turn now; the host wakes it when the job ends.
        let own_vm = self
            .state
            .sub(id)
            .and_then(|(_, s)| s.peer.as_deref())
            .is_some_and(crate::subagents::is_agent_peer);
        let fleet_wait = if own_vm && self.fleet.is_some() {
            crate::fleet_wait::waits(&report)
        } else {
            Vec::new()
        };
        if !fleet_wait.is_empty() {
            stopped = true;
            (self.log)(&format!(
                "subagent {id} waits on fleet job(s) {}",
                fleet_wait.join(", ")
            ));
        }
        // A report that says its code is not landed gets the host's landing
        // follow-up first (no Chief turn); its next report reaches the Chief.
        let land_followup = !held
            && !resuming
            && !stopped
            && self
                .state
                .sub(id)
                .is_some_and(|(_, s)| s.land_followups < crate::sub_watch::LAND_FOLLOWUPS)
            && crate::sub_watch::unlanded(&report);
        if land_followup {
            stopped = true;
        }
        // A report that says it landed or fixed something without the range
        // and the proof gets the host's proof follow-up first, from the same
        // once-per-agent allowance; its next report reaches the Chief.
        let proof_followup = !held
            && !resuming
            && !stopped
            && self
                .state
                .sub(id)
                .is_some_and(|(_, s)| s.land_followups < crate::sub_watch::LAND_FOLLOWUPS)
            && crate::sub_watch::unproven(&report);
        if proof_followup {
            stopped = true;
        }
        let reported_at = self.now();
        let run_ms = if let Some(sub) = self.state.sub_mut(id) {
            // A normal wake can beat a pending resume, too. This
            // report is progress until the last continuation finishes.
            if !stopped && sub.inbox.iter().any(|m| m.continuation) {
                sub.continuation_result = Some(report.clone());
                stopped = true;
            }
            sub.reported_ms = reported_at;
            sub.last_report = report.chars().take(300).collect();
            sub.fleet_wait = fleet_wait;
            sub.status = SubStatus::Done;
            sub.reopened = false;
            sub.closed_resumed = false;
            sub.awaiting_task = false;
            sub.auto_continues = 0;
            sub.continued_ms = 0;
            sub.replace_report(Some(report.clone()));
            sub.stopped = stopped;
            if land_followup || proof_followup {
                sub.continuation_result = Some(report.clone());
                sub.land_followups += 1;
                sub.inbox.insert(
                    0,
                    crate::state::InboxMessage {
                        text: if land_followup {
                            crate::sub_watch::LAND_FOLLOWUP
                        } else {
                            crate::sub_watch::PROOF_FOLLOWUP
                        }
                        .to_owned(),
                        continuation: true,
                        assignment: None,
                        at_ms: now_ms(),
                    },
                );
            }
            if let Some(floor) = floor {
                sub.floor = floor;
            }
            sub.run_ms
        } else {
            0
        };
        self.save();
        let (tools, tool_errors) = events.map_or((0, 0), |events| {
            let mut fold = TurnFold::new();
            for e in events {
                fold.apply(e);
            }
            fold.tool_counts()
        });
        self.trace.emit(
            "subagent.done",
            json!({
                "id": id,
                "spawn": spawn,
                "ms": now_ms().saturating_sub(run_ms),
                "report": self.trace.text(&report),
                "tools": tools,
                "tool_errors": tool_errors,
                "stopped": stopped,
                // What the report says about its code (sub_watch.rs), as
                // flags only: product analytics' "first landed work".
                "landed": !stopped && crate::sub_watch::landed(&report),
                "unlanded": land_followup,
            }),
        );
        (self.log)(&format!("subagent {id} finished"));
        // A loop that waits for this run's final report closes now, by code
        // (memory.rs `close_loops`): only this run's own report, and never a
        // stopped, held or unlanded one.
        if !stopped && !held && !resuming && crate::check_in::report_is_final(&report) {
            self.close_loops(
                &crate::check_in::CloseWhen::AgentDone(id.to_owned()),
                &format!("{id} reported its result"),
            );
        }
        if land_followup {
            (self.log)(&format!("subagent {id}: not landed, followed up"));
            self.trace.emit("subagent.land_followup", json!({"id": id}));
        }
        if proof_followup {
            (self.log)(&format!(
                "subagent {id}: done without range or proof, followed up"
            ));
            self.trace
                .emit("subagent.proof_followup", json!({"id": id}));
        }
        self.mark_workspace(id, true);
        self.deliver(&spawn);
        // A run whose report reaches the Chief is an `agent_done` event
        // (automations.rs); a quiet or held one is not done yet. Never for a
        // subagent another person's turn started (its report runs under the
        // ask floor, an automation's note would not), nor for one an
        // automation's own turn started (it would fire itself again).
        let (title, ask, by_automation) = self.state.sub(id).map_or_else(
            || (String::new(), true, true),
            |(spawn, s)| {
                (
                    s.title.clone(),
                    report_requires_approval(s.policy.as_deref()),
                    self.state
                        .spawns
                        .get(spawn)
                        .is_some_and(|r| r.by_automation),
                )
            },
        );
        if !held && !stopped && !ask && !by_automation {
            self.automation_event(crate::automations::Event::AgentDone {
                id: id.to_owned(),
                title,
                run_ms,
                report: report.clone(),
            });
        }
        // A tell that could not reach its run goes as its next prompt.
        self.flush_inbox(id);
        self.start_queued();
        self.pause_own_vm(id);
    }

    /// Subagent `id`'s run ended: its own VM (`chief-sub-<id>`) pauses now,
    /// unless a tell already started it again.
    fn pause_own_vm(&mut self, id: &str) {
        let own = self
            .state
            .sub(id)
            .and_then(|(_, s)| s.peer.clone())
            .is_some_and(|p| crate::subagents::is_agent_peer(&p));
        if own {
            self.cloud_tick();
        }
    }

    /// A tell that neither steered nor prompted (``Input::TellUndelivered``):
    /// back into the inbox, before what came after it. A subagent whose run
    /// already ended gets it now; else with its next prompt (its run end
    /// flushes the inbox). The Chief gets a quiet note.
    pub(super) fn tell_undelivered(&mut self, id: &str, message: String, error: &str) {
        if self.keep_tell(id, message, error) {
            self.flush_inbox(id);
        }
    }

    /// `message` back first into subagent `id`'s inbox, with a quiet note to
    /// the Chief; true when the subagent's run has already ended.
    fn keep_tell(&mut self, id: &str, message: String, error: &str) -> bool {
        let Some(sub) = self.state.sub_mut(id) else {
            return false;
        };
        sub.inbox.insert(
            0,
            crate::state::InboxMessage {
                text: message,
                continuation: true,
                assignment: None,
                at_ms: now_ms(),
            },
        );
        let ended = matches!(sub.status, SubStatus::Done | SubStatus::Reported);
        self.save();
        self.trace
            .emit("tell.undelivered", json!({"id": id, "error": error}));
        self.queue(
            format!("[{id}] did not get your last message yet ({error}); it is kept and goes with its next prompt."),
            Source::Note,
        );
        ended
    }

    /// Auto-resume (auto_resume.rs) of subagent `id`, whose run just ended
    /// with `report`: None when there is nothing to do (a real report, a
    /// user stop, or auto-resume off); else the note that replaces its
    /// report (`stopped: ...`) and whether it is quiet (a continue is
    /// planned, so the Chief need not act).
    fn plan_auto_resume(
        &mut self,
        id: &str,
        report: &str,
        stopped: bool,
    ) -> Option<(String, bool)> {
        use crate::auto_resume::{Decision, StopKind, chief_note, classify, decide};
        let policy = self.resume_policy?;
        let kind = classify(report, stopped);
        let attempts = self.state.sub(id).map_or(0, |(_, s)| s.resume_attempts);
        if matches!(kind, StopKind::Done | StopKind::UserStopped) {
            if let Some(sub) = self.state.sub_mut(id) {
                sub.resume_attempts = 0;
                sub.moved = false;
                sub.moving = None;
            }
            return None;
        }
        let claude_session = self
            .state
            .sub(id)
            .and_then(|(_, sub)| sub.session_id.as_deref())
            .and_then(|session| self.session_summary(session))
            .is_some_and(|session| session.harness.starts_with("claude"));
        if claude_session
            && crate::gateway::is_refusal(report)
            && let Some(gateway) = &self.gateway
        {
            let event = gateway.record_refusal(id, report);
            if matches!(event, crate::gateway::GatewayEvent::EnteredFallback { .. })
                && let Some(text) = gateway.take_notice()
            {
                self.notice("gateway-wide".into(), text);
            }
        }
        if self.gateway.as_ref().is_some_and(|gateway| {
            gateway.refresh();
            matches!(
                gateway.route_for_subagent(self.settings.families.contains_key("codex")),
                crate::gateway::GatewayRoute::Harness(_)
            )
        }) {
            return Some(self.plan_move(id, "the Claude gateway is unavailable"));
        }
        // A network stop always waits on the probe (off this thread); it
        // returns at once when the endpoint answers.
        let decision = decide(&kind, attempts, &policy, false);
        if let Decision::Move { reason } = &decision {
            return Some(self.plan_move(id, reason));
        }
        let note = chief_note(&decision)?;
        self.trace.emit(
            "subagent.auto_resume",
            json!({"id": id, "kind": format!("{kind:?}"), "attempts": attempts, "decision": format!("{decision:?}")}),
        );
        // WARN: the error journal (`cmux errors`) harvests host.log lines by level word.
        (self.log)(&format!("WARN subagent {id}: {note}"));
        match decision {
            Decision::Report { .. } => {
                if let Some(sub) = self.state.sub_mut(id) {
                    sub.resume_attempts = 0;
                }
                Some((note, false))
            }
            Decision::Retry {
                reason,
                attempt,
                delay,
            } => {
                if let Some(sub) = self.state.sub_mut(id) {
                    sub.resume_attempts = attempt;
                }
                let (tx, id) = (self.tx.clone(), id.to_owned());
                std::thread::spawn(move || {
                    // A bounded backoff before the retry (auto_resume.rs).
                    std::thread::sleep(delay);
                    let _ = tx.send(super::Input::AutoResume {
                        id,
                        attempt,
                        reason,
                        after_network: false,
                        online: true,
                    });
                });
                Some((note, true))
            }
            // Planned above (plan_move).
            Decision::Move { .. } => None,
            Decision::WaitOnline { reason, attempt } => {
                if let Some(sub) = self.state.sub_mut(id) {
                    sub.resume_attempts = attempt;
                }
                let (tx, id, reach) = (self.tx.clone(), id.to_owned(), self.reach.clone());
                let settle = policy.backoff(1).min(std::time::Duration::from_secs(15));
                std::thread::spawn(move || {
                    let online = crate::auto_resume::wait_online(
                        &*reach,
                        crate::auto_resume::NETWORK_POLL,
                        crate::auto_resume::NETWORK_WAIT_MAX,
                        std::thread::sleep,
                    );
                    if online {
                        // Let the link settle before the request.
                        std::thread::sleep(settle);
                    }
                    let _ = tx.send(super::Input::AutoResume {
                        id,
                        attempt,
                        reason,
                        after_network: true,
                        online,
                    });
                });
                Some((note, true))
            }
        }
    }

    /// Subagent `id` stopped because its account hit a usage limit
    /// (`reason`): it continues in a new session on the harness the Chief's
    /// next turn takes, when that is another one and it was not just moved
    /// (the note is quiet then); else the stop is reported as it is.
    fn plan_move(&mut self, id: &str, reason: &str) -> (String, bool) {
        let (session, peer, moved) = self
            .state
            .sub(id)
            .map(|(_, s)| (s.session_id.clone(), s.peer.clone(), s.moved))
            .unwrap_or_default();
        let from = session
            .as_deref()
            .and_then(|sid| self.session_summary(sid))
            .map(|s| s.harness);
        let to = self.next_engine().0.harness;
        let to_exhausted = self.usage_limit_held_harness(&to);
        let target = from.clone().filter(|from| {
            peer.is_none() && !moved && !from.is_empty() && *from != to && !to_exhausted
        });
        self.trace.emit(
            "subagent.auto_move",
            json!({"id": id, "from": from, "to": to, "moving": target.is_some(), "moved_before": moved}),
        );
        let Some(from) = target else {
            if let Some(sub) = self.state.sub_mut(id) {
                sub.resume_attempts = 0;
            }
            let why = if peer.is_some() {
                "it runs on a cloud peer".to_owned()
            } else if moved {
                "it was already moved once".to_owned()
            } else if from.as_deref().is_none_or(str::is_empty) {
                "its harness is not known".to_owned()
            } else if to_exhausted {
                format!("the Chief's harness {to} also hit a usage limit")
            } else {
                format!("the Chief's own turns run on {to} too")
            };
            // WARN: the error journal (`cmux errors`) harvests host.log lines by level word.
            (self.log)(&format!(
                "WARN subagent {id}: usage limit, not moved ({why}): {reason}"
            ));
            return (
                format!(
                    "stopped: its account hit a usage limit ({reason}). It was not moved to another harness ({why}); switch the Chief's engine (`chief engine --harness ...`) and tell it to continue."
                ),
                false,
            );
        };
        if let Some(sub) = self.state.sub_mut(id) {
            sub.resume_attempts = 0;
            sub.moving = Some(to.clone());
        }
        (self.log)(&format!(
            "WARN subagent {id}: its account on {from} hit a usage limit; continuing it on {to}"
        ));
        let _ = self.tx.send(super::Input::AutoMove {
            id: id.to_owned(),
            harness: to.clone(),
        });
        (
            format!(
                "stopped: its account on {from} hit a usage limit, so it continues in a new session on {to}."
            ),
            true,
        )
    }

    /// The summary of acpmux session `id`: the one the brain follows, else
    /// acpmux's.
    fn session_summary(&self, id: &str) -> Option<SessionSummary> {
        self.sessions
            .get(id)
            .cloned()
            .or_else(|| self.agents.session(id).ok().flatten())
    }

    /// The engine of a subagent that starts on `harness`: the next turn's
    /// model and effort when it is that turn's harness.
    pub(super) fn engine_on(&self, harness: &str) -> crate::subagents::SpawnEngine {
        let next = self.next_engine().0;
        let same = next.harness == harness;
        let family = self.family_of(harness);
        crate::subagents::SpawnEngine {
            harness: harness.to_owned(),
            model: next.model.filter(|_| same),
            effort: next.effort.filter(|_| same),
            other_family: (family != self.family_of(&self.settings.harness)).then_some(family),
        }
    }

    /// A move of `id` is due (`Input::AutoMove`): its earlier session's chat
    /// is saved to a file, and it is queued again with its task, that file
    /// and the new harness; the queue starts it in a new session.
    pub(super) fn auto_move_due(&mut self, id: &str, harness: &str) {
        let Some((_, sub)) = self.state.sub(id) else {
            return;
        };
        let current = sub.moving.as_deref() == Some(harness)
            && !sub.cancelled
            && !sub.paused
            && matches!(sub.status, SubStatus::Done | SubStatus::Reported);
        if !current {
            self.trace.emit(
                "subagent.auto_move.skip",
                json!({"id": id, "harness": harness, "status": format!("{:?}", sub.status)}),
            );
            // Not this move any more (it runs again, or was paused or
            // cancelled): a later restart must not start it.
            if let Some(sub) = self.state.sub_mut(id)
                && sub.moving.as_deref() == Some(harness)
            {
                sub.moving = None;
                self.save();
            }
            return;
        }
        let (task, session, policy) =
            (sub.task.clone(), sub.session_id.clone(), sub.policy.clone());
        let summary = session.as_deref().and_then(|s| self.session_summary(s));
        let from = summary
            .as_ref()
            .map_or("another harness", |s| s.harness.as_str())
            .to_owned();
        let cwd = summary
            .as_ref()
            .map(|s| s.cwd.clone())
            .filter(|c| !c.is_empty());
        let transcript = session.as_deref().and_then(|s| self.save_transcript(id, s));
        // Its harness process on the used-up account is no longer followed.
        if let Some(old) = session.as_deref()
            && let Err(e) = self.agents.end_session(old)
        {
            (self.log)(&format!("subagent {id}: ending its earlier session: {e}"));
        }
        let launch = crate::state::QueuedLaunch {
            task: crate::auto_resume::move_prompt(&task, &from, transcript.as_deref()),
            cwd,
            effort: None,
            floor: policy,
            harness: Some(harness.to_owned()),
            model: None,
        };
        if let Some(sub) = self.state.sub_mut(id) {
            sub.status = SubStatus::Queued;
            sub.queued_launch = Some(launch);
            sub.moving = None;
            sub.moved = true;
            sub.session_id = None;
            sub.floor = 0;
            sub.replace_report(None);
            sub.stopped = false;
        }
        self.save();
        self.trace.emit(
            "subagent.auto_move.queued",
            json!({"id": id, "from": from, "to": harness}),
        );
        self.start_queued();
    }

    /// Subagent `id`'s whole chat in acpmux session `session`, in a file
    /// beside the turn sessions' directory; None when it could not be read
    /// or written (logged).
    fn save_transcript(&self, id: &str, session: &str) -> Option<std::path::PathBuf> {
        let events = match self.agents.events(session, 0) {
            Ok(events) => events,
            Err(e) => {
                (self.log)(&format!("subagent {id}: reading its chat to move it: {e}"));
                return None;
            }
        };
        let text = crate::agent_chat::render(&crate::agent_chat::entries(&events));
        let dir = self
            .settings
            .session_dir
            .parent()
            .unwrap_or(&self.settings.session_dir)
            .join("moved");
        let path = dir.join(format!("{id}-{}.md", now_ms()));
        let written = std::fs::create_dir_all(&dir).and_then(|()| std::fs::write(&path, text));
        match written {
            Ok(()) => Some(path),
            Err(e) => {
                (self.log)(&format!(
                    "subagent {id}: saving its chat to {}: {e}",
                    path.display()
                ));
                None
            }
        }
    }

    /// Re-arms the automatic continues a stopped host planned but never
    /// sent ([`crate::state::HostState::pending_auto_resumes`]). Each waits
    /// until the model endpoint answers, so a restart while offline still
    /// waits for the network, then continues as planned.
    pub(super) fn rearm_auto_resumes(&mut self) {
        let moves: Vec<(String, String)> = self
            .state
            .spawns
            .values()
            .flat_map(|r| &r.subs)
            .filter(|s| matches!(s.status, SubStatus::Done | SubStatus::Reported))
            .filter_map(|s| Some((s.id.clone(), s.moving.clone()?)))
            .collect();
        for (id, harness) in moves {
            (self.log)(&format!(
                "subagent {id}: its move to {harness} re-armed after a host restart"
            ));
            let _ = self.tx.send(super::Input::AutoMove { id, harness });
        }
        let Some(policy) = self.resume_policy else {
            return;
        };
        for (id, attempt) in self.state.pending_auto_resumes() {
            (self.log)(&format!(
                "subagent {id}: auto-resume {attempt} re-armed after a host restart"
            ));
            self.trace.emit(
                "subagent.auto_resume.rearm",
                json!({"id": id, "attempt": attempt}),
            );
            let (tx, reach) = (self.tx.clone(), self.reach.clone());
            let settle = policy.backoff(1).min(std::time::Duration::from_secs(15));
            std::thread::spawn(move || {
                let online = crate::auto_resume::wait_online(
                    &*reach,
                    crate::auto_resume::NETWORK_POLL,
                    crate::auto_resume::NETWORK_WAIT_MAX,
                    std::thread::sleep,
                );
                if online {
                    // A bounded pause so a restart loop does not hammer the model.
                    std::thread::sleep(settle);
                }
                let _ = tx.send(super::Input::AutoResume {
                    id,
                    attempt,
                    reason: String::new(),
                    after_network: false,
                    online,
                });
            });
        }
    }

    /// An auto-resume of `id` is due: it is told to continue (its chat shows
    /// the `[auto-resume N]` message), unless it runs again already, a newer
    /// stop replaced this one, or the network never came back (then the
    /// stop is reported).
    pub(super) fn auto_resume_due(
        &mut self,
        id: &str,
        attempt: u32,
        reason: &str,
        after_network: bool,
        online: bool,
    ) {
        let Some((_, sub)) = self.state.sub(id) else {
            return;
        };
        let current = sub.resume_attempts == attempt
            && matches!(sub.status, SubStatus::Done | SubStatus::Reported);
        if !current {
            self.trace.emit(
                "subagent.auto_resume.skip",
                json!({"id": id, "attempt": attempt, "status": format!("{:?}", sub.status)}),
            );
            return;
        }
        if !online {
            let spawn = self.state.sub(id).map(|(s, _)| s.clone());
            if let Some(sub) = self.state.sub_mut(id) {
                sub.resume_attempts = 0;
                sub.status = SubStatus::Done;
                sub.stopped = false;
                sub.replace_report(Some(format!(
                    "stopped after a retryable network error. The model endpoint did not answer for {} min, so auto-resume stopped waiting; tell it to continue when the network is back.",
                    crate::auto_resume::NETWORK_WAIT_MAX.as_secs() / 60
                )));
            }
            self.save();
            if let Some(spawn) = spawn {
                self.deliver(&spawn);
            }
            return;
        }
        let message = crate::auto_resume::continue_prompt(reason, attempt, after_network);
        match self.tell(id, &message) {
            Ok(_) => {
                (self.log)(&format!("subagent {id}: auto-resume {attempt} sent"));
                self.trace.emit(
                    "subagent.auto_resume.sent",
                    json!({"id": id, "attempt": attempt, "after_network": after_network}),
                );
            }
            Err(e) => (self.log)(&format!("subagent {id}: auto-resume {attempt} failed: {e}")),
        }
    }

    /// The subagent's tool calls, model requests and the messages the user
    /// typed into its chat, into the trace (never into the memory).
    fn trace_sub_events(&self, id: &str, events: &[AcpmuxEvent], floor: u64) {
        if !self.trace.is_on() {
            return;
        }
        let scope = json!({"subagent": id});
        let mut fold = TurnFold::after(floor);
        for e in events {
            fold.apply(e);
            if e.dir == "mux" && e.kind == "user_message" {
                let prompt_id = e.msg.get("promptId").and_then(Value::as_str).unwrap_or("");
                if !prompt_id.starts_with(PROMPT_PREFIX) && !super::children::is_notice(&e.msg) {
                    let text = user_text(&e.msg);
                    self.trace.emit(
                        "subagent.input",
                        json!({"id": id, "from": "user", "text": self.trace.text(&text)}),
                    );
                }
            }
        }
        crate::trace::tools(&self.trace, &scope, fold.take_tool_traces());
        crate::trace::requests(&self.trace, &scope, fold.requests());
    }

    /// Under the close setting, closes a finished subagent's workspace.
    /// Its name is never changed (Lawrence 2026-10-19: "I don't like the
    /// checkmark"): the chat tab's own idle state shows that it is done, and
    /// a name the user or the Chief gave it stays. Nothing else closes it:
    /// a finished subagent stays where it was, in the sidebar or in the
    /// "Chief's workspaces" group (Aziz, 2026-11-11: Chief-made agents
    /// vanished from the sidebar).
    fn mark_workspace(&mut self, id: &str, done: bool) {
        if !done {
            if let Some(made) = self.state.sub_mut(id).and_then(|s| s.made.as_mut()) {
                made.expires_ms = None;
            }
            return;
        }
        if let Some(made) = self.state.sub_mut(id).and_then(|s| s.made.as_mut()) {
            made.ended(now_ms());
            self.save();
        }
        if !self.sub_close_on_finish {
            return;
        }
        let (Some(workspaces), Some((_, sub))) = (self.workspaces.clone(), self.state.sub(id))
        else {
            return;
        };
        let Some(key) = sub.workspace.clone() else {
            return;
        };
        // The close setting closes every finished one and forgets it.
        if let Some(sub) = self.state.sub_mut(id) {
            sub.workspace = None;
            super::control::retire_slot_key(sub);
        }
        self.save();
        let (log, id) = (self.log.clone(), id.to_owned());
        std::thread::spawn(move || {
            if let Err(e) = workspaces.close(&key) {
                log(&format!("subagent {id}: closing its workspace: {e}"));
            }
        });
    }

    /// Queues each finished subagent's report of `spawn` as its own item
    /// (or updates the one still queued). A stopped run's is quiet.
    pub(super) fn deliver(&mut self, spawn: &str) {
        self.show_reports(spawn);
        let Some(record) = self.state.spawns.get(spawn) else {
            return;
        };
        let show = self.chief.show_after_report;
        let done: Vec<(String, String, u64, bool, bool)> = record
            .subs
            .iter()
            .filter(|s| s.status == SubStatus::Done && s.report.is_some())
            .map(|s| {
                let report = s.report.as_deref().unwrap_or("");
                let footer = crate::agent_chat::footer(&s.id);
                // What the work left to show, for the "After work" rule; a
                // stopped run's quiet report shows nothing.
                let block = (show && !s.stopped)
                    .then(|| crate::show::block_in(report, s.ws_id.as_deref()))
                    .flatten()
                    .map(|b| format!("\n{b}"))
                    .unwrap_or_default();
                (
                    s.id.clone(),
                    format!("[{}] {report}\n{footer}{block}", s.id),
                    s.report_floor(),
                    report_requires_approval(s.policy.as_deref()),
                    s.stopped,
                )
            })
            .collect();
        for (id, text, floor, requires_approval, quiet) in done {
            // A stopped run (the person's own stop) owes no outcome.
            if !quiet {
                let (report, policy) = self
                    .state
                    .sub(&id)
                    .map(|(_, sub)| (sub.report.clone().unwrap_or_default(), sub.policy.clone()))
                    .unwrap_or_default();
                self.note_finished(&id, &report, policy.as_deref());
            }
            let source = Source::Spawn(SpawnRef {
                spawn: spawn.to_owned(),
                subs: vec![(id.clone(), floor)],
                requires_approval,
                quiet,
            });
            // On its way into the running turn (a steer not read yet): it is
            // logged when the harness reads it, never queued twice.
            let steering = self.steering.iter().any(|st| {
                st.items.iter().any(|q| {
                    matches!(&q.source, Source::Spawn(r) if r.spawn == spawn && r.quiet == quiet && r.subs.iter().any(|(s, f)| *s == id && *f == floor))
                })
            });
            if steering {
                continue;
            }
            // Use the assignment's persisted route for delivery as well
            // as display. A caller waiting on answers_pending observes
            // only that conversation, even after a host restart.
            let conversation = self
                .state
                .sub(&id)
                .and_then(|(_, sub)| sub.report_run.as_ref())
                .and_then(|(chat, _)| self.side_of(Some(chat)));
            let queued = self.queue.iter().position(|q| {
                matches!(&q.source, Source::Spawn(r) if r.spawn == spawn
                    && r.subs.iter().any(|(s, f)| *s == id && (*f == floor || r.quiet)))
            });
            match queued {
                // A quiet report still queued (it waited, or only acked)
                // and now one that wakes: queued anew, so it starts a turn
                // (replacing it in place woke nothing: tests/subagent_waiting.rs).
                Some(k) if !quiet && !self.queue[k].wakes() => {
                    self.queue.remove(k);
                    (self.log)(&format!("subagent {id}: queued its report"));
                    self.queue_in(conversation, text, Vec::new(), source);
                }
                Some(k) => {
                    self.queue[k] = Queued {
                        arrival: self.queue[k].arrival,
                        text,
                        source,
                        images: Vec::new(),
                        conversation,
                        logged: false,
                    }
                }
                None => {
                    (self.log)(&format!(
                        "subagent {id}: queued its report{}",
                        if quiet { " (quiet)" } else { "" }
                    ));
                    self.queue_in(conversation, text, Vec::new(), source);
                }
            }
        }
    }

    /// Old spawn records predate the explicit route. Recover it from durable
    /// provenance, never from whichever conversation Chief currently has open.
    fn report_conversation(&self, record: &SpawnRecord, sub: &SubRecord) -> Option<String> {
        let reassigned = !sub.answers.is_empty() && sub.answers != record.answers;
        if !reassigned && let Some(conversation) = &record.conversation {
            return Some(conversation.clone());
        }
        let answers = if sub.answers.is_empty() {
            &record.answers
        } else {
            &sub.answers
        };
        if let Some((conversation, _)) = self
            .state
            .side
            .iter()
            .find(|(_, floor)| answers.iter().any(|id| floor.ids.contains(id)))
        {
            return Some(conversation.clone());
        }
        // A legacy tell only persisted its answer ids, not its turn. The
        // original spawn's turn cannot establish where that new work belongs.
        // If its answer ids have no retained route, withhold the projection
        // rather than publish a private follow-up into the original channel.
        if reassigned {
            return None;
        }
        // The reply key retains the first logged input's id even after the
        // bounded side-floor message ids have aged out or the host restarted.
        let first = record
            .turn
            .as_deref()?
            .strip_prefix("turn:optchat:")?
            .split(':')
            .next()?
            .parse::<u64>()
            .ok()?;
        let key = self.chat.logged_key(first)?;
        let (conversation, _) = key.rsplit_once('#')?;
        Some(conversation.to_owned())
    }

    /// Resolve old assignments once, before their reports can be consumed. A
    /// migrated record has an origin, so clearing report_run after delivery can
    /// never make a later standalone run inherit the old assignment again.
    fn recover_legacy_report_routes(&mut self, spawn: &str) {
        let Some(record) = self
            .state
            .spawns
            .get(spawn)
            .filter(|r| r.conversation.is_none())
        else {
            return;
        };
        let Some(origin) = self.report_conversation(record, &SubRecord::default()) else {
            return;
        };
        let turn = record.turn.clone().unwrap_or_else(|| spawn.to_owned());
        let routes: Vec<_> = record
            .subs
            .iter()
            .filter(|sub| {
                // The old format records consumption only for the whole spawn.
                // A direct resume overwrites Reported with Running/Done while
                // retaining answers. After any report was consumed, provenance
                // cannot prove which legacy sub still has its first assignment.
                !record.delivered
                    && sub.status != SubStatus::Reported
                    && !sub.stopped
                    && sub.report_run.is_none()
            })
            .filter_map(|sub| {
                self.report_conversation(record, sub)
                    .map(|route| (sub.id.clone(), route))
            })
            .collect();
        let Some(record) = self.state.spawns.get_mut(spawn) else {
            return;
        };
        record.conversation = Some(origin);
        for (id, conversation) in routes {
            if let Some(sub) = record.subs.iter_mut().find(|sub| sub.id == id) {
                sub.report_run = Some((conversation, turn.clone()));
                if sub.answers.is_empty() {
                    sub.answers = record.answers.clone();
                }
            }
        }
        self.save();
    }

    /// Re-queue reports that were persisted as Done before the host reached
    /// `deliver`. A process exit in that window must not strand the report:
    /// `spawn_logged` changes the subagent to Reported once the queued turn is
    /// actually recorded, so replaying here is idempotent across restarts.
    pub(super) fn redeliver_saved_reports(&mut self) {
        // Also normalize a Running snapshot written before archiving on
        // reopen. Logging a receipt and saving the queue stay atomic.
        for record in self.state.spawns.values_mut() {
            for sub in &mut record.subs {
                if sub.status == SubStatus::Running {
                    sub.preserve_result();
                }
            }
        }
        let mut earlier = Vec::new();
        for (spawn, record) in &self.state.spawns {
            for sub in &record.subs {
                for (&receipt, result) in &sub.previous_results {
                    let conversation = self.side_of(result.conversation.as_deref());
                    let footer = crate::agent_chat::footer(&sub.id);
                    let text = format!("[{}] {}\n{footer}", sub.id, result.text);
                    let source = Source::Spawn(SpawnRef {
                        spawn: spawn.clone(),
                        subs: vec![(sub.id.clone(), receipt)],
                        requires_approval: result.requires_approval,
                        quiet: false,
                    });
                    earlier.push((conversation, text, source));
                }
            }
        }
        for (conversation, text, source) in earlier {
            self.queue_in(conversation, text, Vec::new(), source);
        }
        let spawns: Vec<String> = self
            .state
            .spawns
            .iter()
            .filter(|(_, record)| {
                record.subs.iter().any(|sub| {
                    sub.status == SubStatus::Done
                        && !sub.stopped
                        && sub.report.is_some()
                        && (sub.report_run.is_some() || sub.next_receipt > 0)
                })
            })
            .map(|(spawn, _)| spawn.clone())
            .collect();
        for spawn in spawns {
            self.deliver(&spawn);
        }
    }

    /// Display reports on arrival without changing the Chief turn's status. A separate completed
    /// report record stays anchored to the assignment's question even if its original run was pruned.
    /// The owner upserts stable step ids, so a redelivery updates the same row.
    fn show_reports(&mut self, spawn: &str) {
        self.recover_legacy_report_routes(spawn);
        let replayed = self.flush_pending_reports();
        let Some(record) = self.state.spawns.get(spawn) else {
            return;
        };
        let reports: Vec<_> = record
            .subs
            .iter()
            .filter(|sub| sub.status == SubStatus::Done && sub.report.is_some() && !sub.stopped)
            .filter_map(|sub| {
                // Only an outstanding assignment may project a report. The migration
                // above establishes legacy provenance; consumed assignments stay cleared.
                let (conversation, turn) = sub.report_run.as_ref()?;
                let conversation = conversation.clone();
                let answers = &sub.answers;
                let mut run = json!({
                    "id": crate::run::report_run_id(turn),
                    "status": "done",
                    "started_at": record.started_ms.max(sub.run_ms),
                    "answers": answers.iter().take(16).collect::<Vec<_>>(),
                });
                if let Some((root, _)) = self.reply_thread(&conversation, answers) {
                    run["thread_root"] = json!(root);
                }
                let steps = crate::run::report_notes(
                    &sub.id,
                    sub.session_id.as_deref().unwrap_or(""),
                    sub.run_ms,
                    sub.floor,
                    sub.report.as_deref().unwrap_or(""),
                );
                let key = report_key(&conversation, &steps);
                if replayed.contains(&key)
                    || self
                        .state
                        .pending_reports
                        .iter()
                        .any(|pending| report_key(&pending.conversation, &pending.steps) == key)
                {
                    return None;
                }
                Some((conversation, run, steps))
            })
            .collect();
        for (conversation, run, steps) in reports {
            let pending = PendingReport {
                conversation: conversation.clone(),
                run: run.clone(),
                steps: steps.clone(),
            };
            let key = report_key(&pending.conversation, &pending.steps);
            if !self
                .state
                .pending_reports
                .iter()
                .any(|old| report_key(&old.conversation, &old.steps) == key)
            {
                // Persist before the first network call: a process or daemon
                // loss after an ambiguous append can then replay by id.
                self.state.pending_reports.push(pending.clone());
                self.save();
            }
            let mut complete = true;
            let mut transport_failed = false;
            for chunk in crate::run::chunks(steps) {
                let result = match self.daemon.as_mut() {
                    Some(daemon) => daemon.run_append(&conversation, run.clone(), chunk),
                    None => {
                        complete = false;
                        break;
                    }
                };
                if let Err(e) = result {
                    if matches!(&e, OpError::Rejected(reason) if reason == "runs_unsupported") {
                        // This port cannot store display-only runs. Delivery to
                        // Chief still proceeds; reconnecting cannot fix it.
                        (self.log)("agent report display unavailable: runs unsupported");
                        break;
                    }
                    complete = false;
                    if let OpError::Transport(reason) = &e {
                        transport_failed = true;
                        (self.log)(&format!(
                            "appending an agent report failed; reconnecting after transport error: {reason}"
                        ));
                    }
                    (self.log)(&format!(
                        "appending an agent report failed; retaining it for reconnect: {e}"
                    ));
                    break;
                }
            }
            if transport_failed {
                self.drop_daemon();
            }
            if complete {
                self.state
                    .pending_reports
                    .retain(|old| report_key(&old.conversation, &old.steps) != key);
                self.save();
            }
        }
    }

    pub(super) fn flush_pending_reports(&mut self) -> std::collections::HashSet<String> {
        if self.daemon.is_none() {
            return std::collections::HashSet::new();
        }
        let pending = std::mem::take(&mut self.state.pending_reports);
        if pending.is_empty() {
            return std::collections::HashSet::new();
        }
        let mut keep = Vec::new();
        let mut done = std::collections::HashSet::new();
        for report in pending {
            let mut complete = true;
            let mut transport_failed = false;
            for chunk in crate::run::chunks(report.steps.clone()) {
                let result = match self.daemon.as_mut() {
                    Some(daemon) => {
                        daemon.run_append(&report.conversation, report.run.clone(), chunk)
                    }
                    None => {
                        complete = false;
                        break;
                    }
                };
                if let Err(e) = result {
                    if matches!(&e, OpError::Rejected(reason) if reason == "runs_unsupported") {
                        (self.log)("agent report display unavailable: runs unsupported");
                        break;
                    }
                    complete = false;
                    if let OpError::Transport(reason) = &e {
                        transport_failed = true;
                        (self.log)(&format!(
                            "replaying an agent report failed; reconnecting after transport error: {reason}"
                        ));
                    }
                    (self.log)(&format!(
                        "replaying an agent report failed; retaining it: {e}"
                    ));
                    break;
                }
            }
            if transport_failed {
                self.drop_daemon();
            }
            if complete {
                done.insert(report_key(&report.conversation, &report.steps));
            } else {
                keep.push(report);
            }
        }
        self.state.pending_reports = keep;
        self.save();
        done
    }

    /// The report reached the log (as `user`): the trace's `spawn.report`.
    pub(super) fn trace_report_logged(&self, r: &SpawnRef, text: &str) {
        let started = self.state.spawns.get(&r.spawn).map_or(0, |s| s.started_ms);
        self.trace.emit(
            "spawn.report",
            json!({
                "spawn": r.spawn,
                "ids": r.subs.iter().map(|(id, _)| id).collect::<Vec<_>>(),
                "text": self.trace.text(text),
                "ms_since_spawn": now_ms().saturating_sub(started),
            }),
        );
    }

    /// `tell(id, message, key)`: never fails for a known subagent. One that
    /// has no session yet (queued or starting) or is paused keeps it in its
    /// saved inbox, delivered in order the moment it can take it; a queued
    /// one gets it with its task. A repeat of `key` is not sent again.
    pub(super) fn tell_keyed(
        &mut self,
        id: &str,
        message: &str,
        key: Option<&str>,
    ) -> Result<String, String> {
        self.tell_with(id, message, key, false)
    }

    /// `tell_keyed` with `queue` (true: wait for the running turn, a
    /// low-priority FYI; false: steer it in, else interrupt the turn).
    pub(super) fn tell_with(
        &mut self,
        id: &str,
        message: &str,
        key: Option<&str>,
        queue: bool,
    ) -> Result<String, String> {
        self.send_assignment(id, message, key, queue, true)
    }

    fn send_assignment(
        &mut self,
        id: &str,
        message: &str,
        key: Option<&str>,
        queue: bool,
        from_chief: bool,
    ) -> Result<String, String> {
        // acpmux sessions have one send tool, #30082's acpmux_send; tell
        // names subagents (and Chiefs, before it reaches here).
        if let Some(name) = id.trim().strip_prefix("session:") {
            return Err(format!(
                "tell: {id} is an acpmux session; message it with the acpmux_send tool (to: \"{}\")",
                name.trim()
            ));
        }
        let Some((_, sub)) = self.state.sub(id) else {
            return Err(format!("no subagent {id}"));
        };
        if let Some(key) = key
            && sub.tell_keys.iter().any(|k| k == key)
        {
            return Ok(format!(
                "outcome: noop. {id} already has this message (key {key}); it was not sent again"
            ));
        }
        let busy_elsewhere = from_chief
            && (sub.at_work() || sub.continuing())
            && sub.report_run.as_ref().is_some_and(|(chat, _)| {
                self.state.turn.as_ref().is_some_and(|turn| {
                    !turn.answers.is_empty()
                        && turn
                            .conversation
                            .as_ref()
                            .is_some_and(|other| other != chat)
                })
            });
        let hold = busy_elsewhere
            || sub.session_id.is_none()
            || sub.awaiting_task
            || sub.paused
            || (from_chief && sub.inbox.iter().any(|m| m.assignment.is_some()))
            || sub.status == SubStatus::Queued;
        let cancelled = sub.cancelled;
        let peer = sub.peer.clone();
        if sub.vm_deleted {
            return Ok(format!(
                "outcome: refused. {id} finished and its cloud VM {} was deleted after its work was pushed; spawn a new subagent for more work",
                peer.as_deref().unwrap_or("?")
            ));
        }
        self.outcome_resumed(id);
        // B4: its VM was paused while it was idle; it resumes before the
        // message (a rare tell to a finished cloud subagent, seconds).
        if !cancelled
            && let Some(peer) = peer.filter(|p| self.state.cloud_paused.contains(p))
            && let Some(vms) = self.cloud_vms.clone()
        {
            if !vms.available() {
                return Err(format!(
                    "{id}'s cloud VM {peer} is paused and this Mac has no pool tool (~/.config/cloud-subagents/vm-cmd) to resume it; set up the pool tool here (deploy.sh install-vm-cmd) or tell it from the Mac that paused it"
                ));
            }
            let began = std::time::Instant::now();
            vms.resume(&peer)
                .map_err(|e| format!("{id}'s cloud VM {peer} did not resume: {e}"))?;
            (self.log)(&format!(
                "cloud: resumed {peer} for a tell to {id} in {} ms",
                began.elapsed().as_millis()
            ));
            self.state.cloud_paused.remove(&peer);
            self.cloud_idle_since.remove(&peer);
            self.cloud_pause_retry.remove(&peer);
            self.save();
        }
        if cancelled {
            return Ok(format!(
                "outcome: refused. {id} was cancelled; control(action: \"restart\", id: \"{id}\") brings it back"
            ));
        }
        // The messages this tell is for: its next report answers them, in
        // their thread (chief-replies-reactions-DESIGN.md).
        // A peer can speak during an unrelated Chief turn. Its tell
        // carries no authority to change the target's assignment.
        let assigning_turn = self.state.turn.as_ref().filter(|_| from_chief);
        let told_for = assigning_turn
            .map(|t| t.answers.clone())
            .unwrap_or_default();
        let report_run = assigning_turn.and_then(|turn| {
            turn.conversation
                .clone()
                .map(|conversation| (conversation, turn.key.clone()))
        });
        if let Some(key) = key
            && let Some(sub) = self.state.sub_mut(id)
        {
            sub.tell_keys.push(key.to_owned());
            let over = sub
                .tell_keys
                .len()
                .saturating_sub(crate::state::TELL_KEYS_KEPT);
            sub.tell_keys.drain(..over);
        }
        let assignment =
            report_run
                .filter(|_| !told_for.is_empty())
                .map(|run| crate::state::QueuedAssignment {
                    run,
                    answers: told_for,
                });
        let answer = if hold {
            let (status, paused, waiting) = {
                let sub = self.state.sub_mut(id).expect("checked above");
                sub.inbox.push(crate::state::InboxMessage {
                    text: message.to_owned(),
                    assignment: assignment.clone(),
                    continuation: false,
                    at_ms: now_ms(),
                });
                (sub.status, sub.paused, sub.inbox.len())
            };
            self.save();
            self.trace.emit(
                "tell.queued",
                json!({"id": id, "waiting": waiting, "message": self.trace.text(message)}),
            );
            let why = if paused {
                "it is paused; it gets it on control resume".to_owned()
            } else if busy_elsewhere {
                "it will finish the current assignment before taking this one".to_owned()
            } else if status == SubStatus::Queued {
                "it is queued; the message goes in with its task when it starts".to_owned()
            } else {
                "it is starting; it gets it the moment its session exists".to_owned()
            };
            Ok(format!(
                "outcome: queued. Queued for delivery to {id} ({waiting} waiting): {why}. You get a note when it is delivered."
            ))
        } else {
            self.tell_mode(id, message, queue)
                .map(|answer| format!("outcome: done. {answer}"))
        };
        if answer.is_ok() {
            // "Signed in to SITE ...; go on." (chief-auth-escalation): its Feed request closes.
            self.sign_ins.told(id, message);
        }
        if answer.is_ok()
            && !hold
            && let Some(assignment) = assignment
            && let Some(sub) = self.state.sub_mut(id)
        {
            sub.begin_assignment(assignment);
            self.save();
        }
        answer
    }

    /// `peers` for subagent `caller`: the subagents at work (starting,
    /// queued, running, or with a report not read yet), one line each, the
    /// caller marked; then how many finished.
    pub(super) fn agents_list(&self, caller: &str) -> String {
        let mut lines = Vec::new();
        let mut finished = 0usize;
        for sub in self.state.spawns.values().flat_map(|r| r.subs.iter()) {
            if sub.cancelled || sub.status == SubStatus::Reported {
                finished += 1;
                continue;
            }
            let state = match sub.status {
                SubStatus::Starting => "starting",
                SubStatus::Queued => "queued",
                SubStatus::Running if sub.paused => "paused",
                SubStatus::Running => "at work",
                SubStatus::Done => "finished, report not read yet",
                SubStatus::Reported => "finished",
            };
            // A record from before 2026-10-21 carries its workspace's `aN · ` id prefix.
            let title = sub
                .title
                .split_once(" · ")
                .filter(|(id, _)| *id == sub.id)
                .map_or(sub.title.as_str(), |(_, t)| t);
            let you = if sub.id == caller { " (you)" } else { "" };
            let workspace = sub
                .workspace
                .as_deref()
                .map(|w| format!(", workspace {w}"))
                .unwrap_or_default();
            lines.push(format!("- {}{you}: {title} ({state}{workspace})", sub.id));
        }
        if lines.is_empty() {
            lines.push("No other subagent is at work.".to_owned());
        }
        lines.push(format!(
            "{finished} more finished. tell(id, message) sends one a message from you; zoom(\"aN\") reads its chat."
        ));
        lines.join("\n")
    }

    /// `tell` from subagent `from` to subagent `id` (acp-chief-issues.md
    /// #11): `tell_keyed` with a first line that names the sender, so the
    /// receiver knows who asks and how to answer. Never to itself.
    pub(super) fn peer_tell(
        &mut self,
        from: &str,
        id: &str,
        message: &str,
        key: Option<&str>,
    ) -> Result<String, String> {
        if from == id {
            return Err(format!("tell: {id} is you; write to Chief in your report"));
        }
        if self.state.sub(from).is_none() {
            return Err(format!("tell: no subagent {from} sends it"));
        }
        let text = format!(
            "Message from {from} (another subagent of Chief; answer it with tell(\"{from}\", ...) when it asks something):\n\n{message}"
        );
        // A peer never cuts another subagent's turn: it waits when the
        // agent cannot take it mid-turn (a `queue` tell).
        let answer = self.send_assignment(id, &text, key, true, false)?;
        self.trace.emit(
            "tell.peer",
            json!({"from": from, "id": id, "message": self.trace.text(message)}),
        );
        Ok(answer)
    }

    /// A restart between saving a final and sending the next batch,
    /// or an immediate pre-send failure, leaves a durable idle inbox.
    /// Only retry unstarted prompts. A running prompt may have effects.
    pub(super) fn retry_idle_inboxes(&mut self, sessions: Option<&[SessionSummary]>) {
        let ids: Vec<_> = self
            .state
            .spawns
            .values()
            .flat_map(|r| &r.subs)
            .filter(|s| {
                !s.cancelled
                    && !s.paused
                    && matches!(s.status, SubStatus::Done | SubStatus::Reported)
                    && !s.inbox.is_empty()
                    && s.inbox_batch() > 0
                    && sessions.is_none_or(|list| {
                        list.iter().any(|row| {
                            Some(&row.session_id) == s.session_id.as_ref()
                                && matches!(row.status, SessionStatus::Idle | SessionStatus::Ready)
                        })
                    })
            })
            .map(|s| s.id.clone())
            .collect();
        for id in ids {
            self.flush_inbox(&id);
        }
    }

    /// Delivers subagent `id`'s inbox now that it can take it (its session
    /// exists, it is not paused), in order, as one message; a quiet note
    /// tells the Chief.
    pub(super) fn flush_inbox(&mut self, id: &str) {
        let Some((_, sub)) = self.state.sub(id) else {
            return;
        };
        if sub.session_id.is_none()
            || sub.awaiting_task
            || sub.paused
            || sub.moving.is_some()
            || sub.cancelled
        {
            return;
        }
        let count = sub.inbox_batch();
        if count == 0 {
            return;
        }
        let text = inbox_text(&sub.inbox[..count]);
        // Keep the batch durable while prompting. A failure must leave
        // both the queued words and their original destination intact.
        match self.dispatch_tell(id, &text, true, count) {
            Ok(_) => {
                self.trace
                    .emit("tell.delivered", json!({"id": id, "count": count}));
                self.queue(
                    format!("[{id}] got {count} queued message(s) from you."),
                    Source::Note,
                );
            }
            Err(e) => (self.log)(&format!("subagent {id}: delivering its inbox: {e}")),
        }
    }

    /// `tell(id, message)`: the default `tell_mode` (it interrupts).
    pub(super) fn tell(&mut self, id: &str, message: &str) -> Result<String, String> {
        self.tell_mode(id, message, false)
    }

    /// A message to the subagent's session. Into a running turn it is
    /// steered (read between its tool calls); when the agent cannot steer
    /// now, the turn is interrupted and the message is its next prompt
    /// (`tell_unsteered`), or with `queue` it waits for the turn to end
    /// (acpmux queues it). An idle session runs it as a new turn.
    pub(super) fn tell_mode(
        &mut self,
        id: &str,
        message: &str,
        queue: bool,
    ) -> Result<String, String> {
        self.dispatch_tell(id, message, queue, 0)
    }

    fn dispatch_tell(
        &mut self,
        id: &str,
        message: &str,
        queue: bool,
        delivered: usize,
    ) -> Result<String, String> {
        let (spawn, session) = match self.state.sub(id) {
            Some((spawn, sub)) => (
                spawn.clone(),
                sub.session_id
                    .clone()
                    .ok_or_else(|| format!("{id} has no session yet"))?,
            ),
            None => return Err(format!("no subagent {id}")),
        };
        // A `queue` tell is `fyi:`, so a reconnect never flushes it as an
        // interrupt (`flush_queued_tells` takes `tell:` ones only).
        let kind = if queue { "fyi" } else { "tell" };
        let prompt_id = format!("{PROMPT_PREFIX}{kind}:{id}:{}", now_ms());
        let blocks = vec![json!({"type": "text", "text": message})];
        let running = self
            .state
            .sub(id)
            .is_some_and(|(_, s)| matches!(s.status, SubStatus::Running | SubStatus::Starting));
        // A read-now tell stops the agent's current step, and while it waits
        // on the person's approval that step is the request: acpmux would
        // cancel it, and the person's card would read "no longer open" with
        // nobody told (Leo, 2026-10-20: "no silent auto-deny on newer
        // messages"). Such a tell waits for the step instead.
        let awaits_approval = self
            .state
            .sub(id)
            .is_some_and(|(_, s)| s.permission.is_some());
        let interrupt = !queue && !awaits_approval;
        let (agents, forward, sub_id) = (self.agents.clone(), self.tx.clone(), id.to_owned());
        let text = message.to_owned();
        let steered = if running {
            // Reference parity S4: into the running session, read between
            // its tool calls. One that cannot steer now is interrupted, and
            // the message is its next prompt (user 2026-10-20: "interrupt
            // instead of queuing"); a `queue` tell waits after the turn.
            let log = self.log.clone();
            let message = message.to_owned();
            std::thread::spawn(move || {
                // The Chief's own tell is read now: acpmux stops the agent's current step
                // for it, as the pane's Send now does (Lawrence 2026-10-26: "interrupt by
                // default"; a long `cmux-ci wait` no longer holds it). A `queue` tell (a
                // peer's message, an FYI) waits for the step.
                let steered = if interrupt {
                    agents.steer_now(&session, blocks.clone(), &prompt_id)
                } else {
                    agents.steer(&session, blocks.clone(), &prompt_id)
                };
                if let Err(e) = steered {
                    if interrupt {
                        log(&format!(
                            "subagent {sub_id}: the tell could not be steered ({e}); its turn is interrupted"
                        ));
                        let _ = forward.send(super::Input::TellUnsteered {
                            id: sub_id,
                            session,
                            message,
                        });
                        return;
                    }
                    log(&format!(
                        "subagent {sub_id}: the tell could not be steered ({e}); it goes after the current turn"
                    ));
                    let back = forward.clone();
                    if let Err(e) = tell_prompt(
                        &*agents,
                        &session,
                        blocks,
                        &prompt_id,
                        forward,
                        sub_id.clone(),
                    ) {
                        log(&format!(
                            "subagent {sub_id}: the tell did not reach it: {e}; it is kept for its next prompt"
                        ));
                        let _ = back.send(super::Input::TellUndelivered {
                            id: sub_id,
                            message: text,
                            error: e,
                        });
                    }
                }
            });
            true
        } else {
            tell_prompt(&*agents, &session, blocks, &prompt_id, forward, sub_id)?;
            false
        };
        let resumed = if let Some(sub) = self.state.sub_mut(id)
            && sub.status != SubStatus::Running
        {
            // A peer tell may have no new answer ids. Its run still
            // must not inherit the last result's delivery record.
            sub.preserve_result();
            sub.status = SubStatus::Running;
            sub.run_ms = now_ms();
            true
        } else {
            false
        };
        if delivered > 0
            && let Some(sub) = self.state.sub_mut(id)
        {
            let next = sub
                .inbox
                .drain(..delivered)
                .find_map(|message| message.assignment);
            if let Some(assignment) = next {
                sub.begin_assignment(assignment);
            }
        }
        self.save();
        if resumed {
            self.mark_workspace(id, false);
        }
        self.trace.emit(
            "tell",
            json!({"id": id, "spawn": spawn, "from": "chief", "steered": steered, "queue": queue, "message": self.trace.text(message)}),
        );
        let answer = if steered && awaits_approval && !queue {
            format!(
                "sent to {id}; it waits on the person's approval card in Home, so it reads this once that approval is answered (the approval stays open)"
            )
        } else if steered && queue {
            format!("sent to {id}; read between tool calls or after its turn")
        } else if steered {
            format!(
                "sent to {id}; its current step stops so it reads it now (a running subagent or background shell runs on), else its turn restarts with it"
            )
        } else {
            format!("sent to {id}; read after its current step")
        };
        Ok(answer)
    }

    /// A tell whose steer the running turn refused (`tell_mode`): the turn
    /// is interrupted as `control interrupt` does it (`after_stop`, then
    /// `session/cancel`), so the message is its next prompt and the cut run
    /// reports nothing. A second one while the stop is pending joins the
    /// same next prompt. One that ended meanwhile gets it as a new turn;
    /// when the cancel fails it waits after the turn, as a `queue` tell.
    pub(super) fn tell_unsteered(&mut self, id: &str, session: &str, message: &str) {
        let Some((_, sub)) = self.state.sub(id) else {
            return;
        };
        let same = sub.session_id.as_deref() == Some(session);
        let running = same && sub.status == SubStatus::Running && !sub.paused && !sub.cancelled;
        if !running {
            if same
                && !sub.cancelled
                && let Err(e) = self.tell(id, message)
            {
                (self.log)(&format!("subagent {id}: the tell did not reach it: {e}"));
                self.tell_undelivered(id, message.to_owned(), &e);
            }
            return;
        }
        let pending = sub.after_stop.is_some();
        // Interrupting a turn that waits on the person's approval cancels the
        // request behind their back: the tell goes after the turn instead.
        let awaits_approval = sub.permission.is_some();
        if let Some(sub) = self.state.sub_mut(id) {
            sub.after_stop = Some(match sub.after_stop.take() {
                Some(earlier) => format!("{earlier}\n\n{message}"),
                None => message.to_owned(),
            });
        }
        self.save();
        if pending {
            self.trace
                .emit("tell.interrupt", json!({"id": id, "joined": true}));
            return;
        }
        let cancelled = if awaits_approval {
            Err("it waits on the person's approval".to_owned())
        } else {
            self.agents.cancel(session)
        };
        match cancelled {
            Ok(()) => self
                .trace
                .emit("tell.interrupt", json!({"id": id, "joined": false})),
            Err(e) => {
                (self.log)(&format!(
                    "subagent {id}: the tell could not interrupt it ({e}); it goes after the current turn"
                ));
                let text = self
                    .state
                    .sub_mut(id)
                    .and_then(|s| s.after_stop.take())
                    .unwrap_or_else(|| message.to_owned());
                self.save();
                let prompt_id = format!("{PROMPT_PREFIX}tell:{id}:{}", now_ms());
                let blocks = vec![json!({"type": "text", "text": text.clone()})];
                if let Err(e) = tell_prompt(
                    &*self.agents,
                    session,
                    blocks,
                    &prompt_id,
                    self.tx.clone(),
                    id.to_owned(),
                ) {
                    (self.log)(&format!("subagent {id}: the tell did not reach it: {e}"));
                    self.tell_undelivered(id, text, &e);
                }
            }
        }
    }

    /// Chief tells an older host left in a running subagent's acpmux queue
    /// (before tell interrupted by default): taken out of the queue and
    /// sent again now, as one default tell, so none waits behind a long
    /// turn. Read from the session's events since the subagent's floor.
    pub(super) fn flush_queued_tells(&mut self, id: &str) {
        let Some((_, sub)) = self.state.sub(id) else {
            return;
        };
        let Some(session) = sub.session_id.clone() else {
            return;
        };
        if sub.status != SubStatus::Running || sub.paused || sub.cancelled {
            return;
        }
        let events = match self.agents.events(&session, sub.floor) {
            Ok(events) => events,
            Err(e) => {
                (self.log)(&format!(
                    "subagent {id}: its queued tells could not be read: {e}"
                ));
                return;
            }
        };
        let mine = format!("{PROMPT_PREFIX}tell:");
        let mut waiting: Vec<(String, String)> = Vec::new();
        for e in &events {
            let Some(prompt) = e.msg.get("promptId").and_then(Value::as_str) else {
                continue;
            };
            match e.kind.as_str() {
                "queued" if prompt.starts_with(&mine) => {
                    waiting.retain(|(p, _)| p != prompt);
                    waiting.push((prompt.to_owned(), user_text(&e.msg)));
                }
                "user_message" | "queue_removed" | "prompt_refused" => {
                    waiting.retain(|(p, _)| p != prompt);
                }
                _ => {}
            }
        }
        let mut texts = Vec::new();
        for (prompt, text) in waiting {
            match self.agents.remove_queued(&session, &prompt) {
                Ok(true) => texts.push(crate::state::InboxMessage {
                    text,
                    continuation: false,
                    assignment: None,
                    at_ms: now_ms(),
                }),
                Ok(false) => {}
                Err(e) => {
                    (self.log)(&format!(
                        "subagent {id}: its queued tell {prompt} stays queued: {e}"
                    ));
                }
            }
        }
        if texts.is_empty() {
            return;
        }
        let text = inbox_text(&texts);
        self.trace
            .emit("tell.flushed", json!({"id": id, "count": texts.len()}));
        if let Err(e) = self.tell(id, &text) {
            (self.log)(&format!(
                "subagent {id}: its flushed tells did not reach it: {e}"
            ));
        }
    }

    /// After a reconnect: subagents that finished or vanished meanwhile.
    pub(super) fn reconcile_spawns(&mut self, sessions: &[SessionSummary]) {
        // A host that stopped between a session and its task: its brief goes
        // now unless the session shows it (`confirm_brief`), then its tells
        // go as they come.
        let held: Vec<String> = self
            .state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter(|s| s.awaiting_task)
            .map(|s| s.id.clone())
            .collect();
        for id in held {
            self.confirm_brief(&id, true);
            self.sub_prompted(&id);
            self.stop_if_cancelled(&id);
        }
        let open: Vec<(String, Option<String>, Option<String>)> = self
            .state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter(|s| matches!(s.status, SubStatus::Starting | SubStatus::Running))
            .map(|s| (s.id.clone(), s.session_id.clone(), s.daemon.clone()))
            .collect();
        for (id, session, daemon) in open {
            match session {
                None => self.sub_done(
                    &id,
                    "(did not start: the Chief host stopped while starting it)".into(),
                    false,
                    None,
                    None,
                ),
                Some(session) => match sessions.iter().find(|s| s.session_id == session) {
                    Some(summary) => {
                        self.sub_changed(summary);
                    }
                    // A handed-over session: its own link reports it.
                    None if self.reported_elsewhere.contains(&session) => {}
                    // Made on another daemon of this Chief home: absent here
                    // is not gone (2026-12-01: a `cmux chief` host on the
                    // home's own acpmux called six live subagents of the
                    // app's `~/.acpmux` gone, and the app's next host called
                    // the seven it had started gone; a1390 found the same).
                    // That daemon is asked: busy there, it stays at work; ended
                    // there, it reports from there; gone there, it is gone.
                    None if daemon.as_deref().is_some_and(|d| !self.is_this_daemon(d))
                        && self.reconcile_on_other_daemon(
                            &id,
                            &session,
                            daemon.as_deref().unwrap_or_default(),
                        ) => {}
                    None => self.sub_done(
                        &id,
                        "(gone: its session no longer exists, so no report will come)".into(),
                        false,
                        None,
                        None,
                    ),
                },
            }
        }
        // A waiting child may have resumed and finished between links.
        // Recover its result before any other conversation can reuse it.
        let now = self.now();
        let mut waiting: std::collections::HashMap<_, _> = self
            .state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter(|s| {
                s.waiting()
                    && !s.paused
                    && s.daemon.as_deref().is_none_or(|d| self.is_this_daemon(d))
            })
            .filter_map(|s| Some((s.session_id.clone()?, s.id.clone())))
            .collect();
        for session in sessions {
            if waiting.is_empty() {
                break;
            }
            if matches!(session.status, SessionStatus::Ready | SessionStatus::Idle)
                && let Some(id) = waiting.remove(&session.session_id)
            {
                self.check_waiting(&id, &session.session_id, now);
            }
        }
        let spawns: Vec<String> = self.state.spawns.keys().cloned().collect();
        for spawn in spawns {
            self.deliver(&spawn);
        }
        self.retry_idle_inboxes(Some(sessions));
        let running: Vec<String> = self
            .state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter(|s| s.status == SubStatus::Running && s.session_id.is_some())
            // Its session is on another daemon: a flush here would fail.
            .filter(|s| s.daemon.as_deref().is_none_or(|d| self.is_this_daemon(d)))
            .map(|s| s.id.clone())
            .collect();
        for id in running {
            self.flush_queued_tells(&id);
        }
        self.start_queued();
    }

    /// Whether socket `daemon` (a subagent's record) is this host's daemon,
    /// or this port cannot say which daemon it talks to.
    pub(super) fn is_this_daemon(&self, daemon: &str) -> bool {
        self.agents
            .daemon()
            .is_none_or(|here| here == daemon || here == crate::acpmux::same_daemon_key(daemon))
    }

    /// Subagent `id`, whose `session` was made on acpmux `daemon` (not this
    /// host's), read there. True when settled here (kept at work, or done
    /// with what that daemon holds); false: that daemon has no such session,
    /// and it is gone.
    fn reconcile_on_other_daemon(&mut self, id: &str, session: &str, daemon: &str) -> bool {
        let here = self.agents.daemon().unwrap_or_default();
        match self.agents.session_on(daemon, session) {
            Ok(None) => false,
            Ok(Some(s)) if matches!(s.status, SessionStatus::Running | SessionStatus::Waiting) => {
                self.sub_on_other_daemon(id, daemon);
                true
            }
            Ok(Some(s)) if matches!(s.status, SessionStatus::Ready | SessionStatus::Idle) => {
                let floor = self.state.sub(id).map_or(0, |(_, sub)| sub.floor);
                let report = match self.agents.events_on(daemon, session, floor) {
                    Ok(events) => {
                        let (replies, _, _) = super::children::ended_replies(&events);
                        replies
                            .last()
                            .cloned()
                            .unwrap_or_else(|| super::children::NO_REPLY_TEXT.to_owned())
                    }
                    Err(e) => format!("(its report could not be read: {e})"),
                };
                (self.log)(&format!(
                    "subagent {id} finished on acpmux {daemon} while this host ran on {here}"
                ));
                self.sub_done(id, report, false, None, None);
                true
            }
            Ok(Some(s)) => {
                self.sub_done(
                    id,
                    format!(
                        "(stopped without a report: its session is {:?} on acpmux {daemon})",
                        s.status
                    ),
                    false,
                    None,
                    None,
                );
                true
            }
            Err(e) => {
                // Unreadable now: kept, and read again at the next connect.
                (self.log)(&format!(
                    "subagent {id} on acpmux {daemon}: {e}; kept at work"
                ));
                true
            }
        }
    }

    /// Subagent `id` runs on acpmux `daemon`, not this host's: kept at work,
    /// and the Chief hears it once per host run (never "gone"), so it neither
    /// tells the person the work was lost nor starts it again.
    fn sub_on_other_daemon(&mut self, id: &str, daemon: &str) {
        let here = self.agents.daemon().unwrap_or_default();
        if self.on_other_daemon.insert(id.to_owned()) {
            (self.log)(&format!(
                "subagent {id} runs on acpmux {daemon}, not this host's {here}: still at work, not gone"
            ));
            self.trace.emit(
                "subagent.other_daemon",
                json!({"id": id, "daemon": daemon, "here": here}),
            );
            self.queue(
                format!(
                    "[{id}] runs on another acpmux daemon ({daemon}) than this Chief host's ({here}): it is not gone and still at work; its report comes once the Chief host runs on that daemon again. Do not start its task again."
                ),
                Source::Note,
            );
        }
    }

    /// The live cap: `control cap` (0: none) over the env's.
    pub(super) fn live_cap(&self) -> Option<usize> {
        self.live_cap_source().map(crate::subagents::LiveCap::n)
    }

    /// The live cap with where it came from (`control cap` over the env).
    pub(super) fn live_cap_source(&self) -> Option<crate::subagents::LiveCap> {
        use crate::subagents::LiveCap;
        match self.state.live_cap {
            Some(0) => None,
            Some(n) => Some(LiveCap::Control(n)),
            None => {
                // An explicit environment cap wins over the machine limit,
                // as it did before the safe default was added.
                if let Some(n) = self.max_live {
                    return Some(LiveCap::Env(n));
                }
                // The machine's own limit (machine_limits.rs): its ceiling,
                // and while it is over budget no new start past the floor.
                let machine = self.machine_limit.as_ref().map(|m| {
                    let over = self.machine_over.is_some();
                    let n = crate::machine_limits::allowed(m.ceiling, self.live_subs(), over);
                    (n, over)
                });
                match (self.default_max_live, machine) {
                    (Some(default), Some((machine, over))) => {
                        let n = default.min(machine);
                        Some(if over {
                            LiveCap::Busy(n)
                        } else if machine < default {
                            LiveCap::Machine(n)
                        } else {
                            LiveCap::Default(n)
                        })
                    }
                    (Some(default), None) => Some(LiveCap::Default(default)),
                    (None, Some((n, over))) => {
                        Some(if over { LiveCap::Busy(n) } else { LiveCap::Machine(n) })
                    }
                    (None, None) => None,
                }
            }
        }
    }

    /// Reads the machine's load again (each subagent tick); a machine back
    /// within budget starts its queued helpers.
    pub(super) fn read_machine_load(&mut self) {
        let Some(m) = self.machine_limit.as_ref() else {
            return;
        };
        let over = (m.load)();
        if over != self.machine_over {
            match &over {
                Some(why) => (self.log)(&format!(
                    "machine over budget ({why}): new helpers wait in the queue"
                )),
                None => (self.log)("machine within budget again: queued helpers start"),
            }
        }
        let freed = self.machine_over.is_some() && over.is_none();
        self.machine_over = over;
        if freed {
            self.start_queued();
        }
    }

    /// Helpers queued now, in the order they will start (`start_queued`'s).
    pub(super) fn queued_count(&self) -> usize {
        self.state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter(|s| s.status == SubStatus::Queued && !s.cancelled && !s.paused)
            .count()
    }

    /// Subagents starting or running now on this machine (cloud ones, on a
    /// peer, take no slot).
    pub(super) fn live_subs(&self) -> usize {
        self.state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter(|s| s.peer.is_none())
            .filter(|s| s.at_work())
            .count()
    }

    /// Starts queued subagents, oldest first, while slots are free.
    pub(super) fn start_queued(&mut self) {
        while self.live_cap().is_none_or(|n| self.live_subs() < n) {
            let next = self
                .state
                .spawns
                .iter()
                .flat_map(|(spawn, r)| r.subs.iter().map(move |s| (spawn, s)))
                .filter(|(_, s)| s.status == SubStatus::Queued && !s.cancelled && !s.paused)
                .min_by_key(|(_, s)| {
                    (
                        -s.priority,
                        s.id.trim_start_matches('a')
                            .parse::<u64>()
                            .unwrap_or(u64::MAX),
                    )
                })
                .map(|(spawn, s)| (spawn.clone(), s.id.clone()));
            let Some((spawn, id)) = next else { return };
            if !self.start_one(&spawn, &id, "a slot is free") {
                continue;
            }
        }
    }

    /// chief.stop {start: name} (Start now on a queued agent's tab in Home,
    /// user 2026-11-07 msg 23835): queued subagent `name` starts at once,
    /// past the live cap, the others keep their places. Answers
    /// `{"started": bool, "note"?, "error"?}`.
    pub(super) fn start_subagent_now(&mut self, name: &str) -> Value {
        let found = self.state.spawns.iter().find_map(|(spawn, r)| {
            r.subs
                .iter()
                .find(|s| s.id == name)
                .map(|s| (spawn.clone(), s.status, s.cancelled))
        });
        let Some((spawn, status, cancelled)) = found else {
            return json!({"started": false, "error": format!("no subagent {name}")});
        };
        if status != SubStatus::Queued || cancelled {
            return json!({"started": false, "error": format!("{name} is not queued")});
        }
        if let Some(s) = self.state.sub_mut(name) {
            // The person asked for it by name: a pause no longer holds it.
            s.paused = false;
        }
        if !self.start_one(&spawn, name, "the user started it now") {
            return json!({"started": false, "error": "this Chief host cannot start queued subagents"});
        }
        (self.log)(&format!("the owner started subagent {name} past the cap"));
        json!({"started": true, "note": format!("Started by the user: {name}.")})
    }

    /// Starts queued subagent `id` of spawn `spawn` now (no cap check): its
    /// launch goes to the starter, its inbox with it. False when the host
    /// cannot start it (it failed, and says why).
    fn start_one(&mut self, spawn: &str, id: &str, why: &str) -> bool {
        let Some((_, s)) = self.state.sub(id) else {
            return false;
        };
        // A tell for a later run must wait until the original task
        // finishes, even if the session has yet to be created.
        let extra = s
            .inbox
            .iter()
            .take_while(|m| m.assignment.is_none())
            .count();
        let mut queued = crate::subagents::QueuedStart {
            id: s.id.clone(),
            spawn: spawn.to_owned(),
            launch: s.queued_launch.clone(),
            engine: None,
            extra: (extra > 0).then(|| inbox_text(&s.inbox[..extra])),
        };
        queued.engine = match queued.launch.as_ref().and_then(|l| l.harness.as_deref()) {
            Some(harness) => Some(self.engine_on(harness)),
            None => self.spawn_engine(),
        };
        let id = queued.id.clone();
        let sent = self
            .sub_starter
            .as_ref()
            .is_some_and(|starter| starter.send(queued).is_ok());
        if !sent {
            self.sub_failed(&id, "this Chief host cannot start queued subagents");
            return false;
        }
        let mut delivered = 0;
        if let Some(sub) = self.state.sub_mut(&id) {
            sub.status = SubStatus::Starting;
            sub.run_ms = now_ms();
            sub.queued_launch = None;
            // Its inbox went in with its task.
            delivered = extra;
            sub.inbox.drain(..extra);
        }
        if delivered > 0 {
            self.queue(
                format!("[{id}] got {delivered} queued message(s) from you with its task."),
                Source::Note,
            );
        }
        self.save();
        (self.log)(&format!("subagent {id}: {why}, starting it"));
        true
    }

    /// `text` with every mention of this Chief's subagents written as its link
    /// (`workspaces::link_subagents`): the user's reply shows them as links
    /// whether or not the model wrote one.
    ///
    /// Then the last pass (`reply_links::link_refs_named`): a bare cmux id (`ws_…`, `tab_…`,
    /// `pane_…`), a GitHub reference and a path that exists on this Mac become their
    /// `cmux://`, `https://github.com` and `file://` links (Lawrence 2026-10-26: "reply with
    /// links to stuff properly", cmux#25572); a subagent's workspace id is named by its title.
    pub(super) fn link_subagents(&self, text: &str) -> String {
        let linked = crate::workspaces::link_subagents(text, &self.settings.parent, |id| {
            self.state.sub(id).and_then(|(_, s)| s.session_id.clone())
        });
        let home = std::env::var_os("HOME")
            .map(std::path::PathBuf::from)
            .unwrap_or_default();
        // Paths only on a Chief host on the person's Mac: a cloud VM's paths are not files
        // that Home or iOS can open as `file://`.
        let mac = cfg!(target_os = "macos");
        let name_of = |ws: &str| {
            self.state
                .spawns
                .values()
                .flat_map(|r| &r.subs)
                .find_map(|s| {
                    (s.ws_id.as_deref() == Some(ws) && !s.title.is_empty()).then(|| s.title.clone())
                })
        };
        crate::reply_links::link_refs_named(&linked, &home, &|p| mac && p.exists(), &name_of)
    }

    /// chief.stop {name}: subagent `name` stops as with chief.stop (its
    /// report comes quiet), the reference's "Stopped by the user: X.".
    pub(super) fn stop_subagent(&mut self, name: &str) -> Value {
        let live = self.state.sub(name).is_some_and(|(_, s)| {
            matches!(
                s.status,
                SubStatus::Starting | SubStatus::Running | SubStatus::Queued
            )
        });
        if !live {
            return json!({"stopped": false, "error": format!("no subagent {name} at work")});
        }
        let StopPick {
            stopped,
            starting,
            errors,
        } = self.stop_subagents_where(|id| id == name);
        if stopped.is_empty() {
            let error = errors
                .into_iter()
                .next()
                .unwrap_or_else(|| format!("no subagent {name} at work"));
            return json!({"stopped": false, "error": error});
        }
        (self.log)(&format!("the owner stopped subagent {name}"));
        self.save();
        self.start_queued();
        let note = starting_note(&starting)
            .unwrap_or_else(|| format!("Stopped by the user: {}.", stopped.join(", ")));
        json!({"stopped": true, "subagents": stopped, "note": note})
    }

    /// chief.stop {all: true} ("Stop all agents", never a plain Stop): the
    /// running turn and every subagent at work or queued stop; the answer
    /// names them for the undo toast's list and its Restart.
    pub(super) fn stop_all(&mut self) -> Value {
        let turn = self.owner_stop()["stopped"].as_bool().unwrap_or(false);
        let StopPick {
            stopped,
            starting,
            errors,
        } = self.stop_subagents_where(|_| true);
        if !stopped.is_empty() {
            (self.log)(&format!(
                "the owner stopped all agents: {}",
                stopped.join(", ")
            ));
            self.save();
        }
        // A cancel acpmux refused stopped nothing: that one is in `errors`,
        // never in `subagents` (so Restart never touches it).
        let mut answer = json!({"stopped": turn, "subagents": stopped, "errors": errors});
        if let Some(note) = starting_note(&starting) {
            answer["note"] = json!(note);
        }
        answer
    }

    /// chief.stop {restart: [ids]}: Restart on the stop-all toast. A started
    /// one goes on in its own session (control restart: told to continue);
    /// one stopped before it started is queued again with its task.
    pub(super) fn restart_subagents(&mut self, names: &[String]) -> Value {
        let mut restarted = Vec::new();
        let mut errors = Vec::new();
        for name in names {
            let Some(sub) = self.state.sub(name).map(|(_, s)| s.clone()) else {
                errors.push(format!("no subagent {name}"));
                continue;
            };
            // Only one the user stopped: a second Restart, or one already
            // back at work, is left as it is.
            if !sub.cancelled {
                errors.push(format!("{name} is not stopped"));
                continue;
            }
            let still_starting = (sub.status == SubStatus::Starting && sub.session_id.is_none())
                || (sub.session_id.is_some() && sub.awaiting_task);
            let result = match (sub.status, sub.session_id.is_some()) {
                // Stopped while it was starting (no session, or its task not
                // sent yet): it just goes on as it starts. Queued again it
                // would start twice; a cancel now would cut its task turn.
                _ if still_starting => {
                    if let Some(s) = self.state.sub_mut(name) {
                        s.cancelled = false;
                        s.paused = false;
                    }
                    Ok(format!("outcome: done. {name} goes on as it starts"))
                }
                // Its cancelled turn has not ended yet: the message waits
                // for that end (after_stop), never steered into a turn
                // that is ending.
                (SubStatus::Starting | SubStatus::Running, true) => {
                    if let Some(s) = self.state.sub_mut(name) {
                        s.cancelled = false;
                        s.paused = false;
                        s.resume_attempts = 0;
                    }
                    self.control_interrupt(&sub, Some(super::control::RESTART_PROMPT))
                }
                (_, true) => self.control_restart(&sub, None),
                (_, false) => self.queue_again(&sub),
            };
            match result {
                Ok(text) if !text.starts_with("outcome: refused") => restarted.push(name.clone()),
                // Not restarted (acpmux refused the cancel that ends its
                // stopped turn, say): it stays stopped as it was, so a
                // later Restart still brings it back.
                Ok(text) | Err(text) => {
                    if let Some(s) = self.state.sub_mut(name) {
                        s.cancelled = sub.cancelled;
                        s.paused = sub.paused;
                        s.resume_attempts = sub.resume_attempts;
                    }
                    errors.push(format!("{name}: {text}"));
                }
            }
        }
        if !restarted.is_empty() {
            (self.log)(&format!("the owner restarted {}", restarted.join(", ")));
        }
        self.save();
        self.start_queued();
        json!({"restarted": restarted, "errors": errors})
    }

    /// Subagent `sub`, stopped before it started, queued again with its
    /// task.
    fn queue_again(&mut self, sub: &SubRecord) -> Result<String, String> {
        let launch = sub
            .queued_launch
            .clone()
            .unwrap_or_else(|| crate::state::QueuedLaunch {
                task: sub.task.clone(),
                cwd: None,
                effort: None,
                floor: sub.policy.clone(),
                harness: None,
                model: None,
            });
        let s = self
            .state
            .sub_mut(&sub.id)
            .ok_or_else(|| format!("no subagent {}", sub.id))?;
        s.status = SubStatus::Queued;
        s.queued_launch = Some(launch);
        s.cancelled = false;
        s.paused = false;
        s.stopped = false;
        s.replace_report(None);
        Ok(format!("outcome: done. {} is queued again", sub.id))
    }

    /// A background shell (Claude Code's run_in_background) outlives the
    /// turn that started it: a stop or cancel of the subagent ends it too.
    pub(super) fn end_background_processes(&self, id: &str, session: &str) {
        match self.agents.kill_processes(session) {
            Ok(0) => {}
            Ok(n) => (self.log)(&format!("subagent {id}: ended {n} background process(es)")),
            Err(e) => (self.log)(&format!(
                "subagent {id}: ending its background processes: {e}"
            )),
        }
    }

    /// Stops the subagents at work (or queued) whose id `pick` takes.
    fn stop_subagents_where(&mut self, pick: impl Fn(&str) -> bool) -> StopPick {
        let subs: Vec<(String, SubStatus, Option<String>)> = self
            .state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter(|s| {
                pick(&s.id)
                    && matches!(
                        s.status,
                        SubStatus::Starting | SubStatus::Running | SubStatus::Queued
                    )
            })
            .map(|s| (s.id.clone(), s.status, s.session_id.clone()))
            .collect();
        // Nothing a picked one was told is sent after the stop (kept aside:
        // a refused cancel gives it back), and each picked queued one is
        // cancelled before any stops: a slot one frees never starts another
        // picked one.
        let mut told = std::collections::HashMap::new();
        for (id, status, _) in &subs {
            if let Some(s) = self.state.sub_mut(id) {
                told.insert(
                    id.clone(),
                    (s.after_stop.take(), std::mem::take(&mut s.inbox)),
                );
                if *status == SubStatus::Queued {
                    s.cancelled = true;
                    s.told_ms = now_ms();
                }
            }
        }
        let mut stopped = Vec::new();
        let mut starting = Vec::new();
        let mut errors = Vec::new();
        for (id, status, session) in subs {
            match (status, session) {
                (SubStatus::Queued, _) => {
                    self.sub_done(
                        &id,
                        "(stopped by the user before it started)".into(),
                        true,
                        None,
                        None,
                    );
                }
                (_, Some(session)) => {
                    // Its task is not sent yet: the cancel may land before
                    // its turn does, so it is stopped again as it starts
                    // (best effort, `stop_if_cancelled`).
                    if self.state.sub(&id).is_some_and(|(_, s)| s.awaiting_task) {
                        starting.push(id.clone());
                    }
                    if let Err(e) = self.agents.cancel(&session) {
                        (self.log)(&format!("subagent {id}: stopping it: {e}"));
                        // Not stopped: it stays as it was.
                        if let Some(s) = self.state.sub_mut(&id)
                            && let Some((after_stop, inbox)) = told.remove(&id)
                        {
                            s.after_stop = after_stop;
                            s.inbox = inbox;
                        }
                        starting.retain(|s| s != &id);
                        errors.push(format!("{id}: its turn did not stop: {e}"));
                        continue;
                    }
                    self.end_background_processes(&id, &session);
                    // Stopped for good: no longer at work, even when its
                    // session never ends the turn (#7).
                    if let Some(s) = self.state.sub_mut(&id) {
                        s.cancelled = true;
                        s.told_ms = now_ms();
                    }
                }
                // Its session is not made yet: cancelled now, so its turn
                // is cancelled as soon as it starts (`stop_if_cancelled`).
                (_, None) => {
                    if let Some(s) = self.state.sub_mut(&id) {
                        s.cancelled = true;
                        s.told_ms = now_ms();
                    }
                    starting.push(id.clone());
                }
            }
            stopped.push(id);
        }
        stopped.sort_by_key(|id| id_order(id));
        starting.sort_by_key(|id| id_order(id));
        StopPick {
            stopped,
            starting,
            errors,
        }
    }

    /// Subagent `id`'s task turn started at acpmux. One cancelled while it
    /// was starting is cancelled again now: the cancel sent as its prompt
    /// went out (`SubagentPrompted`) is lost when it reached acpmux before
    /// the prompt did. Only its task prompt's turn comes here, and only
    /// while it is still cancelled: a Restart in between lets it run.
    pub(super) fn sub_turn_started(&mut self, id: &str, prompt_id: &str) {
        self.trace.emit(
            "subagent.turn_started",
            json!({"id": id, "prompt": prompt_id}),
        );
        if let Some(sub) = self.state.sub_mut(id)
            && sub.brief.take().is_some()
        {
            self.save();
        }
        self.stop_if_cancelled(id);
    }

    /// A subagent cancelled while it was starting has its first prompt
    /// sent, or its task turn started (`sub_turn_started`): its turn is
    /// cancelled now. A cancel acpmux refuses leaves it at work, and the
    /// Chief is told: the stop's answer already went out saying it stopped.
    pub(super) fn stop_if_cancelled(&mut self, id: &str) {
        let Some(session) = self
            .state
            .sub(id)
            .filter(|(_, s)| s.cancelled && s.status == SubStatus::Running)
            .and_then(|(_, s)| s.session_id.clone())
        else {
            return;
        };
        match self.agents.cancel(&session) {
            Ok(()) => {
                self.end_background_processes(id, &session);
                (self.log)(&format!(
                    "subagent {id}: stopped as it started (it was stopped while starting)"
                ));
            }
            // Its turn goes on: it is at work again, not stopped.
            Err(e) => {
                (self.log)(&format!(
                    "subagent {id}: stopping it as it started: {e}; it goes on"
                ));
                if let Some(s) = self.state.sub_mut(id) {
                    s.cancelled = false;
                }
                self.save();
                self.trace
                    .emit("subagent.stop_refused", json!({"id": id, "error": e}));
                self.queue(
                    format!(
                        "[{id}] did not stop: it was stopped while it was starting, and acpmux refused to cancel its turn ({e}). It goes on with its task."
                    ),
                    Source::Note,
                );
            }
        }
    }
}

/// What a stop of several subagents did: the ones it stopped (in id
/// order, the still-starting ones among them), and one line per one whose
/// cancel acpmux refused.
struct StopPick {
    stopped: Vec<String>,
    starting: Vec<String>,
    errors: Vec<String>,
}

/// `a12` sorts after `a2`.
fn id_order(id: &str) -> u64 {
    id.trim_start_matches('a')
        .parse::<u64>()
        .unwrap_or(u64::MAX)
}

/// The answer's note for subagents stopped while still starting.
fn starting_note(starting: &[String]) -> Option<String> {
    match starting {
        [] => None,
        [one] => Some(format!(
            "{one} is still starting; it stops as soon as it starts."
        )),
        many => Some(format!(
            "{} are still starting; they stop as soon as they start.",
            many.join(", ")
        )),
    }
}

#[cfg(test)]
#[allow(clippy::items_after_test_module)] // impl Brain items follow; moving them is the owner's change
mod security_tests {
    use super::report_requires_approval;

    #[test]
    fn only_a_spawn_floor_report_holds_the_next_turn() {
        assert!(report_requires_approval(Some("ask")));
        assert!(!report_requires_approval(None));
        assert!(!report_requires_approval(Some("unknown")));
        assert!(!report_requires_approval(Some("approve-all")));
    }
}

/// What the at-work line adds: their tasks are not finished yet.
const AT_WORK_NOT_DONE: &str = "Their tasks are not done until each reports: never say they are finished, and keep any reply about them to what is under way.";

/// A subagent's name in `<open-items>`: its workspace title, else its task.
fn name_of(s: &SubRecord) -> &str {
    if s.title.trim().is_empty() {
        s.task.as_str()
    } else {
        s.title.as_str()
    }
}

/// The most rows `<open-items>` shows (the newest first); the rest are counted.
const OPEN_ITEMS_MAX: usize = 30;

impl Brain {
    /// `<open-items>`: what the host knows is still open, so the Chief's
    /// sleep notes need not carry it as prose (tests/open_items.rs). One row
    /// per subagent at work or waiting: its title, state and for how long,
    /// its last report's first words, and whether a Chief post named it
    /// since that report; then the finished subagents no post told yet.
    /// None when nothing is open. After the delta, never logged.
    pub(super) fn open_items_block(&self) -> Option<String> {
        use super::control::{minutes, one_line, state_name};
        let now = self.now();
        let mut open: Vec<&SubRecord> = self
            .state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter(|s| s.at_work() || s.waiting())
            .collect();
        open.sort_by_key(|s| std::cmp::Reverse(s.reported_ms.max(s.run_ms)));
        let untold: Vec<String> = self
            .state
            .untold
            .iter()
            .filter_map(|u| {
                let (_, s) = self.state.sub(&u.id)?;
                (!s.at_work() && !s.waiting())
                    .then(|| format!("{} ({})", s.id, one_line(name_of(s), 50)))
            })
            .collect();
        if open.is_empty() && untold.is_empty() {
            return None;
        }
        let mut lines = vec![
            "<open-items>".to_owned(),
            "What is still open, kept by the host (no need to repeat it in a sleep note):"
                .to_owned(),
        ];
        for s in open.iter().take(OPEN_ITEMS_MAX) {
            let since = if s.waiting() { s.waiting_ms } else { s.run_ms };
            let state = state_name(s, now);
            let mut row = format!("- {} · {} · {state}", s.id, one_line(name_of(s), 50));
            if since > 0 {
                row.push_str(&format!(" {}", minutes(now.saturating_sub(since))));
            }
            let report = s.last_report.as_str();
            if s.reported_ms > 0 && !report.is_empty() {
                let told = if s.told_ms >= s.reported_ms {
                    "told"
                } else {
                    "not told yet"
                };
                row.push_str(&format!(
                    " · last report {} ago, {told}: \"{}\"",
                    minutes(now.saturating_sub(s.reported_ms)),
                    one_line(report, 90)
                ));
            }
            lines.push(row);
        }
        if open.len() > OPEN_ITEMS_MAX {
            lines.push(format!(
                "- and {} more at work",
                open.len() - OPEN_ITEMS_MAX
            ));
        }
        if !untold.is_empty() {
            lines.push(format!("Finished, not told yet: {}.", untold.join(", ")));
        }
        lines.push("</open-items>".to_owned());
        Some(lines.join("\n"))
    }

    /// `Subagents at work now: a1, a3. ...` when any runs (a turn's line
    /// after the view); None when none does. It also says their work is not
    /// done yet, so a turn never reports a task finished while the subagent
    /// doing it still runs (issue 25577).
    pub(super) fn at_work_line(&self) -> Option<String> {
        let ids: Vec<&str> = self
            .state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .filter(|s| s.at_work() || s.waiting())
            .map(|s| s.id.as_str())
            .collect();
        (!ids.is_empty()).then(|| {
            format!(
                "Subagents at work now: {}. {AT_WORK_NOT_DONE}",
                ids.join(", ")
            )
        })
    }

    /// A running subagent spawned under the spawn floor: the floor stays
    /// `ask` while one lives (`spawn_policy`).
    pub(super) fn ask_subagent_live(&self) -> bool {
        self.state
            .spawns
            .values()
            .flat_map(|r| r.subs.iter())
            .any(|s| {
                s.policy.as_deref() == Some(crate::approval::ASK)
                    && matches!(s.status, SubStatus::Starting | SubStatus::Running)
            })
    }

    /// A permission request of subagent session `session_id`, when it is
    /// one: an ask subagent's is refused at once (as an ask child's), any
    /// other's reaches the Chief as a note. True when handled.
    pub(super) fn sub_permission(
        &mut self,
        session_id: &str,
        permission_id: &str,
        request: &Value,
    ) -> bool {
        let Some(id) = self.state.sub_by_session(session_id) else {
            return false;
        };
        let ask = self
            .state
            .sub(&id)
            .is_some_and(|(_, s)| s.policy.as_deref() == Some(crate::approval::ASK));
        let summary: SessionSummary = match serde_json::from_value(json!({
            "sessionId": session_id, "name": id, "status": "running",
            "tags": {crate::subagents::SUBAGENT_TAG: id, crate::approval::POLICY_TAG: if ask { crate::approval::ASK } else { "" }},
        })) {
            Ok(s) => s,
            Err(_) => return true,
        };
        let previous = self.state.sub(&id).and_then(|(_, s)| s.permission.clone());
        let unchanged = previous
            .as_ref()
            .is_some_and(|p| p.id == permission_id && p.request == *request);
        if !unchanged {
            if let Some(previous) = &previous {
                self.forget_unanswered(session_id, &previous.id);
            }
            self.cancel_home_approval(&id);
            if let Some(sub) = self.state.sub_mut(&id) {
                let asked_by = Some(sub.title.trim().to_owned()).filter(|t| !t.is_empty());
                sub.permission = Some(crate::state::PendingPermission {
                    id: permission_id.to_owned(),
                    request: request.clone(),
                    home_message: None,
                    home_closed: false,
                    asked_by,
                });
            }
        }
        self.save();
        if ask {
            self.child_permission(&summary, permission_id.to_owned(), request.clone());
            return true;
        }
        self.present_home_approval(&id);
        if !unchanged && !self.home_approval_queued(&id) {
            // Home cannot draw this request as Allow once / Deny: open the
            // subagent's workspace, whose tab can answer it, instead of
            // letting it be denied where nobody sees it (Leo, 2026-11-03).
            self.show_for_permission(&id);
        }
        let shown = self
            .state
            .sub(&id)
            .is_some_and(|(_, s)| self.approval_shown(s));
        let text = super::control::permission_note(&id, request, shown);
        self.queue(text, Source::Note);
        if !shown {
            // No Allow button yet: denied once overdue, unless its Home card
            // arrives (which forgets this watch), its workspace opens, or the
            // Chief denies or steers it first.
            self.watch_unanswered(
                crate::approval::Pending {
                    session_id: session_id.to_owned(),
                    permission_id: permission_id.to_owned(),
                    tool: crate::approval::tool_name(request),
                    request: request.clone(),
                    child: Some(id.clone()),
                },
                "the subagent has no local workspace and its permission remains unanswered",
            );
        }
        true
    }

    /// Opens local subagent `id`'s workspace (when it has none) so its tab shows a prompt
    /// Home cannot. Nothing when this host makes no workspaces, or for a
    /// peer, an `ask` subagent or one that has a workspace already.
    fn show_for_permission(&mut self, id: &str) {
        let Some((_, sub)) = self.state.sub(id) else {
            return;
        };
        if self.workspaces.is_none()
            || sub.peer.is_some()
            || sub.workspace.is_some()
            || sub.session_id.is_none()
            || sub.policy.as_deref() == Some(crate::approval::ASK)
        {
            return;
        }
        let (reply, answer) = std::sync::mpsc::channel();
        self.control_workspace(
            &crate::tools::ControlCall {
                action: "show".into(),
                id: Some(id.to_owned()),
                ..crate::tools::ControlCall::default()
            },
            reply,
        );
        // The open runs on its own thread; its outcome comes back as
        // SubagentWorkspaceShown or SubagentWorkspaceFailed.
        drop(answer);
    }

    /// Whether the person's app shows `sub`'s prompt with an Allow button
    /// that works: a local subagent with a workspace (its agent tab), or a
    /// Home card the conversation owner acknowledged. Such a request waits
    /// for the person; only one with neither is denied once overdue.
    pub(super) fn approval_shown(&self, sub: &crate::state::SubRecord) -> bool {
        sub.peer.is_none()
            && (sub.workspace.is_some()
                || sub.permission.as_ref().is_some_and(|p| {
                    p.home_message.is_some() && !p.home_closed && self.home_approvals_available()
                }))
    }
}

/// A tell as the subagent's next prompt; its answer goes to the brain.
/// The prompt that resumes a subagent whose session closed mid-run (`resume_closed`).
const CLOSED_RESUME: &str = "Your session closed before you reported (the Chief or its daemon restarted). Go on with your task where it stopped: run again any command that was cut off, then report.";

/// How long a sent brief may take to show in its session before it goes
/// again: acpmux shows a prompt (`user_message`) as it takes it, so this is
/// only a swamped daemon's lag.
pub(super) const BRIEF_WAIT: std::time::Duration = std::time::Duration::from_secs(2 * 60);

/// The most times a brief is sent before its run ends as never started.
pub(super) const BRIEF_SENDS: u32 = 3;

/// Whether acpmux took any send of subagent `id`'s brief: a prompt or turn
/// start with one of its prompt ids (`optchat-sub:<id>`, alone or followed by
/// `:`), or one with no prompt id at all (an acpmux that does not echo ids).
pub(super) fn brief_landed(events: &[AcpmuxEvent], id: &str) -> bool {
    let ours = format!("{PROMPT_PREFIX}sub:{id}");
    events.iter().any(|e| {
        e.dir == "mux"
            && matches!(e.kind.as_str(), "user_message" | "turn_started")
            && match e.msg.get("promptId").and_then(Value::as_str) {
                Some(p) => p
                    .strip_prefix(&ours)
                    .is_some_and(|rest| rest.is_empty() || rest.starts_with(':')),
                None => true,
            }
    })
}

/// Sends subagent `sub_id`'s brief again: its answer comes back as the first
/// send's did (`Spawner::forward_answer`), and a lost link comes back as
/// `SubagentPromptLost`.
fn brief_prompt(
    agents: &dyn crate::acpmux::AgentPort,
    session: &str,
    blocks: Vec<Value>,
    prompt_id: &str,
    forward: std::sync::mpsc::Sender<super::Input>,
    sub_id: String,
) -> Result<(), String> {
    let (tx, rx) = std::sync::mpsc::channel();
    agents.start_prompt(session, blocks, prompt_id, tx)?;
    let prompt_id = prompt_id.to_owned();
    std::thread::spawn(move || {
        while let Ok(signal) = rx.recv() {
            match signal {
                crate::acpmux::TurnSignal::Changed
                | crate::acpmux::TurnSignal::Handoff
                | crate::acpmux::TurnSignal::Noted
                | crate::acpmux::TurnSignal::Streamed => {}
                crate::acpmux::TurnSignal::Done(mut answer) => {
                    if let Ok(value) = &mut answer
                        && let Some(fields) = value.as_object_mut()
                    {
                        fields.insert("chief_prompt_id".into(), json!(prompt_id));
                    }
                    let _ = forward.send(super::Input::SubagentAnswer { id: sub_id, answer });
                    return;
                }
                crate::acpmux::TurnSignal::Lost => {
                    let _ = forward.send(super::Input::SubagentPromptLost {
                        id: sub_id,
                        prompt_id,
                    });
                    return;
                }
            }
        }
    });
    Ok(())
}

fn tell_prompt(
    agents: &dyn crate::acpmux::AgentPort,
    session: &str,
    blocks: Vec<Value>,
    prompt_id: &str,
    forward: std::sync::mpsc::Sender<super::Input>,
    sub_id: String,
) -> Result<(), String> {
    let (tx, rx) = std::sync::mpsc::channel();
    agents.start_prompt(session, blocks, prompt_id, tx)?;
    std::thread::spawn(move || {
        while let Ok(signal) = rx.recv() {
            match signal {
                crate::acpmux::TurnSignal::Changed
                | crate::acpmux::TurnSignal::Handoff
                | crate::acpmux::TurnSignal::Noted
                | crate::acpmux::TurnSignal::Streamed => {}
                crate::acpmux::TurnSignal::Done(answer) => {
                    let _ = forward.send(super::Input::SubagentAnswer { id: sub_id, answer });
                    return;
                }
                crate::acpmux::TurnSignal::Lost => return,
            }
        }
    });
    Ok(())
}

/// Inbox messages as one prompt, oldest first.
pub(super) fn inbox_text(messages: &[crate::state::InboxMessage]) -> String {
    match messages {
        [one] => one.text.clone(),
        many => many
            .iter()
            .enumerate()
            .map(|(k, m)| format!("Message {} from the Chief:\n{}", k + 1, m.text))
            .collect::<Vec<_>>()
            .join("\n\n"),
    }
}

/// The text of a prompt acpmux recorded (`user_message`).
fn user_text(msg: &serde_json::Map<String, Value>) -> String {
    if let Some(text) = msg.get("text").and_then(Value::as_str) {
        return text.to_owned();
    }
    msg.get("prompt")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|b| b.get("text").and_then(Value::as_str))
        .collect::<Vec<_>>()
        .join("\n")
}

/// The first of `count` numbers in a row, from `from` on, none of which is
/// `taken` (an `a<N>` whose acpmux session name exists): acpmux refuses a
/// session name it holds, so a counter that restarted below the old
/// sessions (memory deleted, sessions kept) would fail every spawn.
pub(crate) fn free_subagent_run(from: u64, count: u64, taken: &[u64]) -> u64 {
    let mut first = from;
    while let Some(hit) = taken
        .iter()
        .filter(|&&n| n >= first && n < first + count)
        .max()
    {
        first = hit + 1;
    }
    first
}

/// The highest `a<N>` any recorded spawn gave, 0 when none did.
pub(crate) fn highest_subagent(spawns: &std::collections::BTreeMap<String, SpawnRecord>) -> u64 {
    spawns
        .values()
        .flat_map(|record| record.subs.iter())
        .filter_map(|sub| sub.id.strip_prefix('a')?.parse::<u64>().ok())
        .max()
        .unwrap_or(0)
}
