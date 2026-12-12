//! Part of `Hub`; see `hub/mod.rs`. An agent host whose binary was moved or replaced since it
//! started restarts on the binary installed now and resumes the same conversation (`claude
//! --resume`, ACP `session/load`) once nothing runs in it: no turn, no question, no background
//! process or subagent, nothing under it but its MCP servers (`idle.rs` `respawn_when_quiet`).
//! Never cancelled, never cut mid-work. Checked once the daemon has adopted the agents the
//! previous one left (`daemon.rs`).
//!
//! An app update moves the bundle that every running host was started from: nightly-update swaps
//! `/Applications/cmux NIGHTLY.app` and keeps the old bundle in its backup folder, so each host
//! (and the MCP servers under its harness) then runs the old file from the backup while the path
//! it was started as (its argv0) now names the new one. On cosmic-gray (2026-11-04) 46 such
//! processes outlived the update by hours, and a Chief refuses an acpmux peer that runs from
//! outside the installed app. Leo, on "If an old chat acts oddly, restarting that chat fixes
//! it": "Surely we can do things gracefully and efficiently/effectively".
//!
//! Stale is judged per host, by file identity (device and inode), never by comparing paths or
//! this daemon's own binary: the file the host runs against the file now at the path it was
//! started as. A symlink or hard link to the same binary is the same file, and a DEV daemon
//! adopting hosts the installed app started leaves them alone while their binary is still the
//! installed one, so switching daemons does not cycle every chat. A host whose identity cannot be
//! read, or whose argv0 is not an absolute path, is left alone (unknown is not stale). A Home
//! Chief session is included (unlike Update Everything), for the refusal above.

use super::*;

#[path = "agy_account_follow.rs"]
mod agy_account_follow;

use std::collections::BTreeSet;
use std::path::Path;

/// A file's identity: (device, inode).
type FileId = (u64, u64);

impl Hub {
    /// Every live local agent whose host runs a binary other than the one now at the path it was
    /// started as: an idle one ends at once and stays asleep (`end_idle_stale`); any other is
    /// marked to restart once nothing runs in it (`Session::respawn_when_quiet`): the idle pass
    /// ends it after a short quiet period, under every gate an idle exit has (no turn, nothing
    /// queued, no question, no background process or subagent, no sub-session at work, the
    /// census of what runs under it), and its next prompt starts it on the installed binary, as a
    /// hibernated chat wakes. A session with no running agent is left alone: it starts on the
    /// installed binary at its next prompt.
    ///
    /// Before, an agent at work restarted at once when no turn was open, or when its turn ended,
    /// whatever ran in it: each cmux NIGHTLY install (every 20-30 min, 2026-11-17) restarted a
    /// coordinator 10-20 s after the new daemon adopted its host, its 10-15 background subagents
    /// and waits cut mid-task. The host it ran on was alive and adopted. Leo: "the dream is
    /// infinite chats of infinite length".
    pub(crate) async fn respawn_stale_hosts(self: &Arc<Self>) -> HarnessRestarts {
        let mut hosts = Vec::new();
        for session in self.sessions() {
            let pid = session
                .child
                .lock()
                .await
                .as_ref()
                .and_then(|c| c.host_record())
                .map(|r| r.host_pid);
            if let Some(pid) = pid {
                hosts.push((session.id.clone(), running_file(pid), launched_file(pid)));
            }
        }
        let stale = stale_hosts(hosts);
        if stale.is_empty() {
            return HarnessRestarts::default();
        }
        // An idle one ends and stays asleep: its next open or prompt starts it on the installed
        // binary, as a hibernated chat wakes (`idle.rs`). Restarting it at once started an agent
        // for every chat that was up at an update, the idle Chief sub-sessions among them: 30 at
        // one cmux NIGHTLY relaunch (2026-11-15), each a Claude process for its two idle minutes.
        let (mut slept, mut marked): (usize, usize) = (0, 0);
        for id in &stale {
            let Ok(session) = self.resolve(id) else { continue };
            if self.end_idle_stale(&session).await {
                slept = slept.saturating_add(1);
            } else {
                self.respawn_when_quiet(&session);
                marked = marked.saturating_add(1);
            }
        }
        tracing::info!(
            count = marked,
            slept,
            "agent hosts run a binary that was moved or replaced since they started: the idle \
             ones ended, the rest end once nothing runs in them; each starts on the installed one \
             when opened or sent to"
        );
        HarnessRestarts { after_turn: marked, ..HarnessRestarts::default() }
    }

    /// Restarts every live local agent sent through a vault egress proxy start other than this
    /// daemon's (`vault/egress.rs` `stale_proxy_env`): the previous daemon's proxy, whose port
    /// may be closed and whose CA the agent trusts, is gone with it. On one machine
    /// (2026-11-21 21:44Z) 20 chats went `harness_unavailable` on `ECONNREFUSED` this way after
    /// daemon restarts, each retried in the same process until the retries ran out. Idle ones
    /// hibernate only after the idle gates and census find no work, then start fresh when
    /// opened or sent to.
    pub(crate) async fn respawn_stale_proxies(self: &Arc<Self>) -> HarnessRestarts {
        let mut stale = BTreeSet::new();
        for session in self.sessions() {
            if self.proxy_stale(&session).await {
                stale.insert(session.id.clone());
            }
        }
        if stale.is_empty() {
            return HarnessRestarts::default();
        }
        let mut now = 0;
        let mut marked = 0;
        for id in &stale {
            if let Ok(session) = self.resolve(id) {
                // A proxy can become stale while a chat is between turns. Reuse the
                // full quietness/census path immediately in that case; active work stays
                // marked and is hibernated only after it really becomes quiet.
                if self.end_quiet_stale(&session, "stale-proxy", None).await {
                    now += 1;
                } else {
                    self.respawn_when_quiet_required(&session);
                    marked += 1;
                }
            }
        }
        tracing::info!(
            code = "vault.egress_stale_agents",
            now,
            after_turn = marked,
            "agents on a stale proxy wait for quiet and hibernate before their next prompt"
        );
        HarnessRestarts { now, after_turn: marked, ..HarnessRestarts::default() }
    }

    /// Whether `session`'s live agent was started on another start of this machine's vault
    /// egress proxy (`vault::egress::stale_proxy_pid`, read from its harness's environment).
    pub(super) async fn proxy_stale(&self, session: &Session) -> bool {
        let pid =
            session.child.lock().await.as_ref().and_then(|c| {
                c.host_record().map(|r| r.harness_pid.unwrap_or(r.host_pid)).or(c.pid)
            });
        pid.is_some_and(crate::vault::egress::stale_proxy_pid)
    }

    /// Before an automatic retry of a cut turn (`auto_resume.rs`): an agent [`Self::proxy_stale`]
    /// ends first, so the retry's prompt starts a fresh one on this daemon's proxy and resumes
    /// the same conversation, instead of sending the retry into the process that cannot reach
    /// it. The idle gates and census must find no work; only this firing continuation is
    /// exempt, since its prompt starts the replacement. Whether it ended the agent.
    pub(super) async fn end_stale_proxy_before_retry(
        self: &Arc<Self>,
        session: &Arc<Session>,
        fired_gen: u64,
    ) -> bool {
        if !self.proxy_stale(session).await {
            return false;
        }
        let ended = self.end_quiet_stale(session, "stale-proxy-retry", Some(fired_gen)).await;
        if !ended {
            self.respawn_when_quiet_required(session);
        }
        ended
    }

    /// Before an automatic retry of a turn cut by a refused connection (`ECONNREFUSED`,
    /// [`super::turn_errors::is_refused_connection`]): the agent may hold a proxy port that
    /// moved under the same CA, which [`Self::proxy_stale`] cannot see, so every attempt in that
    /// process fails the same way. On the attempts [`refused_restart_due`] names, the agent ends
    /// first (same gates as [`Self::end_stale_proxy_before_retry`]) and the retry starts a fresh
    /// one on the same conversation. A real outage restarts only every third attempt.
    /// Whether it ended the agent.
    pub(super) async fn end_refused_before_retry(
        self: &Arc<Self>,
        session: &Arc<Session>,
        cut_turn: &str,
        error: &str,
        attempt: usize,
        fired_gen: u64,
    ) -> bool {
        if !refused_restart_due(error, attempt) {
            return false;
        }
        self.end_refused_agent(
            session,
            cut_turn,
            serde_json::json!({"attempt": attempt}),
            fired_gen,
        )
        .await
    }

    /// The person's Retry of a turn cut by a refused connection: the agent that refused is
    /// likely dead or holds a moved proxy port, so it ends first every time (a click is its own
    /// bound) and the resend starts a fresh one on the same conversation, as
    /// [`Self::end_refused_before_retry`] does on its attempts. Whether it ended the agent.
    pub(super) async fn end_refused_before_manual_retry(
        self: &Arc<Self>,
        session: &Arc<Session>,
        cut_turn: &str,
        error: &str,
        fired_gen: u64,
    ) -> bool {
        if !super::turn_errors::is_refused_connection(error) {
            return false;
        }
        self.end_refused_agent(session, cut_turn, serde_json::json!({"manual": true}), fired_gen)
            .await
    }

    /// Ends the live agent before a refused retry resends (`end_quiet_stale`'s gates), or marks
    /// it to restart when quiet when it cannot end now; logs `auto_resume_refused_restart` with
    /// `why` (the attempt, or `manual`).
    async fn end_refused_agent(
        self: &Arc<Self>,
        session: &Arc<Session>,
        cut_turn: &str,
        why: serde_json::Value,
        fired_gen: u64,
    ) -> bool {
        if session.child.lock().await.is_none() {
            return false;
        }
        let ended = self.end_quiet_stale(session, "refused-retry", Some(fired_gen)).await;
        if !ended {
            self.respawn_when_quiet_required(session);
        }
        let mut msg = serde_json::json!({"turnId": cut_turn, "ended": ended});
        if let (Some(m), Some(w)) = (msg.as_object_mut(), why.as_object()) {
            m.extend(w.clone());
        }
        self.append(session, "mux", "auto_resume_refused_restart", msg);
        ended
    }

    /// A route, credential or gateway change marks a live harness to restart when quiet. An
    /// automatic continuation is the one prompt that must not run on the old environment, so it
    /// may hibernate that marked harness immediately before firing. The continuation itself is
    /// exempted by [`Self::retry_restart_eligible`]; every other idle gate and the process census
    /// still applies, and a queued prompt, question or descendant keeps the old harness alive.
    pub(super) async fn end_marked_restart_before_retry(
        self: &Arc<Self>,
        session: &Arc<Session>,
        fired_gen: u64,
    ) -> bool {
        if !session.respawn_when_quiet.load(Ordering::SeqCst) {
            return false;
        }
        self.end_quiet_stale(session, "restart-when-quiet-retry", Some(fired_gen)).await
    }

    /// Ends `session`'s agent when it is idle as the idle pass judges it (`idle.rs`
    /// `idle_eligible`, under the same leases) and marks the chat hibernated, so a person's open
    /// wakes it. A turn, a queued prompt, a question, a background process or subagent, or any
    /// start under way keeps it for the restart once quiet (`respawn_when_quiet`).
    async fn end_idle_stale(&self, session: &Arc<Session>) -> bool {
        self.end_idle_stale_for(session, "stale-binary").await
    }

    async fn end_idle_stale_for(&self, session: &Arc<Session>, cause: &'static str) -> bool {
        self.end_quiet_stale(session, cause, None).await
    }

    /// The immediate automatic exit uses the same leases, activity checks, census and
    /// hibernation as the idle pass. Unknown descendants keep the agent alive. Only the
    /// firing retry caller may omit its own continuation from the eligibility check.
    pub(super) async fn end_quiet_stale(
        &self,
        session: &Arc<Session>,
        cause: &'static str,
        firing_retry: Option<u64>,
    ) -> bool {
        let eligible = || {
            if self.shutting_down() {
                return false;
            }
            if let Some(generation) = firing_retry {
                session.auto_resume.current(generation) && self.retry_restart_eligible(session)
            } else {
                self.idle_eligible(session)
            }
        };
        if !eligible() {
            return false;
        }
        let Some(child) = session.child.lock().await.clone() else { return false };
        let sidecars = self.sidecars(session, &child).await;
        let turn = session.turn_lock.try_lock();
        let using = session.harness_use.try_write();
        let spawning = session.spawn_lock.try_lock();
        let same = session.child.lock().await.as_ref().is_some_and(|c| Arc::ptr_eq(c, &child));
        if turn.is_err() || using.is_err() || spawning.is_err() || !same || !eligible() {
            return false;
        }
        let Some((seen, link_lost)) =
            self.quiet_stale_census(session, &child, sidecars, &eligible).await
        else {
            return false;
        };
        if !self.hibernate_held(session, link_lost, Some(seen), firing_retry).await {
            return false;
        }
        tracing::info!(session = %session.id, cause, "hibernated: stale agent passed every quietness gate and the census");
        true
    }

    async fn quiet_stale_census(
        &self,
        session: &Session,
        child: &ChildAgent,
        sidecars: Option<crate::sidecar_census::Servers>,
        eligible: &impl Fn() -> bool,
    ) -> Option<(u64, bool)> {
        let seen = session.last_active.load(Ordering::SeqCst);
        let census = self.idle_census(child.pid, sidecars, false).await;
        if !matches!(census, super::idle_census::Census::Clear) {
            self.note_refusal(session, &census);
            return None;
        }
        let link_lost = child.host_record().is_some() && !child.is_alive().await;
        Self::drain_inbound(session).await;
        (session.last_active.load(Ordering::SeqCst) == seen && eligible())
            .then_some((seen, link_lost))
    }

    /// Called with the next prompt's turn claimed. The admission deadline can return that
    /// prompt to the durable queue while it waits. Every new claimant runs the same gate.
    pub(super) async fn wait_required_prompt_restart(
        self: &Arc<Self>,
        session: &Arc<Session>,
        cancels: u64,
        no_wait: bool,
    ) -> Result<(), RpcError> {
        while session.respawn_required.load(Ordering::SeqCst) {
            if self.shutting_down() {
                return Err(super::shutdown::shutting_down_error());
            }
            if session.moving().is_some() {
                return Err(super::queue::moving_error(session));
            }
            if session.cancels.load(Ordering::SeqCst) != cancels
                || session.status() == SessionStatus::Closed
            {
                return Err(super::turns::stopped_before_prompt());
            }
            if self.try_required_prompt_restart(session, cancels).await {
                break;
            }
            if no_wait {
                return Err(super::auto_resume::retry_turn::busy());
            }
            // An unreported descendant can exit without notifying the daemon. Only the
            // prompt that owns the turn needs to recheck its census.
            tokio::time::sleep(std::time::Duration::from_secs(1)).await;
        }
        Ok(())
    }

    async fn try_required_prompt_restart(
        self: &Arc<Self>,
        session: &Arc<Session>,
        cancels: u64,
    ) -> bool {
        let Ok(using) = session.harness_use.clone().try_write_owned() else { return false };
        let Ok(spawning) = session.spawn_lock.clone().try_lock_owned() else { return false };
        let restart = async {
            let child = session.child.lock().await.clone();
            let Some(child) = child else { return true };
            let eligible = || self.required_prompt_restart_eligible(session, cancels);
            if !eligible() {
                return false;
            }
            let sidecars = self.sidecars(session, &child).await;
            let Some((seen, link_lost)) =
                self.quiet_stale_census(session, &child, sidecars, &eligible).await
            else {
                return false;
            };
            let hub = Arc::clone(self);
            let session = Arc::clone(session);
            // task-owner: the spawn and harness-use leases serialize committed teardown.
            // Admission can defer while it finishes. Only teardown outlives the caller.
            self.scope
                .spawn_named("required-prompt-restart", async move {
                    let _leases = (using, spawning);
                    if !hub.required_prompt_restart_eligible(&session, cancels) {
                        return false;
                    }
                    hub.hibernate_held(&session, link_lost, Some(seen), None).await
                })
                .await
                .unwrap_or(false)
        };
        tokio::time::timeout(super::prompt_admission::ADMISSION_BOUND, restart)
            .await
            .unwrap_or(false)
    }

    fn required_prompt_restart_eligible(&self, session: &Session, cancels: u64) -> bool {
        session.respawn_required.load(Ordering::SeqCst)
            && session.cancels.load(Ordering::SeqCst) == cancels
            && session.moving().is_none()
            && self.prompt_restart_eligible(session)
    }

    /// Once the agents the previous daemon left are adopted, on a task of its own: an agent whose
    /// harness profile changed (`profile_respawn.rs`), then one whose host runs a moved or
    /// replaced binary, then one sent through an earlier daemon's vault egress proxy, restarts
    /// between turns. One after the other, so a session both would
    /// restart restarts once: the second pass finds it already on the new binary, or already
    /// marked for its turn end.
    pub(crate) fn spawn_startup_respawns(self: &Arc<Self>) {
        // And the agy account guard, which restarts chats on another account (`agy_pin.rs`).
        self.spawn_agy_account_follow();
        let hub = self.clone();
        tokio::spawn(async move {
            let profiles = hub.respawn_changed_profiles().await;
            for (session, error) in &profiles.failed {
                tracing::warn!(%session, %error, "profile respawn");
            }
            let stale = hub.respawn_stale_hosts().await;
            for (session, error) in &stale.failed {
                tracing::warn!(%session, %error, "stale host respawn");
            }
            let proxies = hub.respawn_stale_proxies().await;
            for (session, error) in &proxies.failed {
                tracing::warn!(%session, %error, "stale proxy respawn");
            }
            if stale.now + stale.after_turn > 0 {
                tracing::info!(
                    now = stale.now,
                    after_turn = stale.after_turn,
                    failed = stale.failed.len(),
                    "stale host respawn"
                );
            }
        });
    }
}

/// The sessions whose host's running file is known and differs from the file at the path it was
/// started as.
fn stale_hosts(
    hosts: impl IntoIterator<Item = (String, Option<FileId>, Option<FileId>)>,
) -> BTreeSet<String> {
    hosts
        .into_iter()
        .filter(
            |(_, running, launched)| matches!((running, launched), (Some(r), Some(l)) if r != l),
        )
        .map(|(id, _, _)| id)
        .collect()
}

#[cfg(unix)]
fn file_id(path: &Path) -> Option<FileId> {
    use std::os::unix::fs::MetadataExt as _;
    std::fs::metadata(path).ok().map(|m| (m.dev(), m.ino()))
}

#[cfg(not(unix))]
fn file_id(_path: &Path) -> Option<FileId> {
    None
}

/// The file `pid` runs: the path the kernel reports for it now (`proc_pidpath` on macOS, the
/// `/proc/<pid>/exe` link on Linux, both of which follow a rename of the file or its bundle). A binary
/// replaced in place rather than moved reads as the new file there, so it is left to the next restart.
#[cfg(unix)]
fn running_file(pid: u32) -> Option<FileId> {
    file_id(&crate::agent_host::tree::exe(pid)?)
}

/// Windows has no process tree reader here, so no host reads as stale.
#[cfg(not(unix))]
fn running_file(_pid: u32) -> Option<FileId> {
    None
}

/// The file now at the path `pid` was started as (its argv0, absolute only), symlinks followed.
#[cfg(unix)]
fn launched_file(pid: u32) -> Option<FileId> {
    let argv0 = crate::agent_host::tree::argv(pid)?.into_iter().next()?;
    let path = Path::new(&argv0);
    path.is_absolute().then(|| file_id(path)).flatten()
}

#[cfg(not(unix))]
fn launched_file(_pid: u32) -> Option<FileId> {
    None
}

/// Whether attempt `attempt` of a chain cut by `error` restarts its agent first: a refused
/// connection on attempt 2 (the first retry already failed in this process), then every third
/// attempt (5, 8, 11, ...), so a gateway that is really down does not churn a process per try.
pub(super) fn refused_restart_due(error: &str, attempt: usize) -> bool {
    attempt >= 2
        && (attempt - 2).is_multiple_of(3)
        && super::turn_errors::is_refused_connection(error)
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "stale_host_respawn_tests.rs"]
mod tests;
