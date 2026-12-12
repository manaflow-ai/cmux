//! Part of `Hub`; see `hub/mod.rs`. An agent host left in an ended macOS login is ended at
//! adoption, never adopted.
//!
//! A login can end while its processes run on: WindowServer crashed on 2026-12-03, the person
//! logged in again, and the daemon and its agent hosts kept running in the old audit session. A
//! process there cannot read the login keychain or cfprefsd, so every Claude turn failed "Not
//! logged in" and Codex failed "Failed to synchronize managed preferences". The app starts a new
//! daemon in the new login, but that daemon adopted the old hosts, and their chats kept failing.
//!
//! So a daemon that is the login at the screen ends a host whose audit session is another one
//! ([`Hub::end_host_of_other_login`], at every adoption: the start's pass in `adopt_record` and a
//! prompt's `readopt`). The graphic access bit alone proves nothing: an ended session keeps it,
//! and a daemon started in place from a shell of the old login would end every healthy host of
//! the new one. Both ids come from the daemon's cached login check
//! (`daemon::login_session::checked`: one `launchctl print`, kept 30 s, so a pass reads it
//! once). The chat's next prompt starts a new host here, resumed on its conversation
//! (`lifecycle_cold_start.rs`). A read that fails proves nothing, so the host is adopted as
//! before; other platforms read nothing.
//!
//! Accepted: a host a daemon in an ssh session started is in another session too, and a GUI
//! daemon that takes over ends it (its chat resumes on the next prompt). The hosts must run where
//! the person's keychain is. The app keeps a daemon whose reported `guiSession` is null (an ssh
//! daemon), so this takeover does not happen in the crash case.

use super::*;
use crate::agent_host::{self, Liveness};

/// The reads [`ends_for_login`] decides from. Real ones on macOS; tests inject theirs
/// (`LOGIN_READS`). Both block: they run off the runtime.
#[derive(Clone, Copy)]
pub(super) struct LoginReads {
    /// This daemon's GUI session and the login at the screen now, from one cached check.
    pub(super) login_now: fn() -> Option<(u32, u32)>,
    /// The audit session of a process, by pid.
    pub(super) session_of: fn(u32) -> Option<u32>,
}

/// A daemon with no GUI session (an ssh one) never asks launchd (`checked`): it ends no host.
#[cfg(target_os = "macos")]
fn login_now() -> Option<(u32, u32)> {
    crate::daemon::login_session::checked().and_then(|c| Some((c.daemon, c.login?)))
}

impl LoginReads {
    #[cfg(target_os = "macos")]
    const REAL: Self =
        Self { login_now, session_of: crate::daemon::login_session::audit_session_of };
    /// Nothing is read, so every host is adopted as before.
    #[cfg(not(target_os = "macos"))]
    const REAL: Self = Self { login_now: || None, session_of: |_| None };

    fn now() -> Self {
        #[cfg(test)]
        if let Some(reads) = LOGIN_READS.get() {
            return reads;
        }
        Self::REAL
    }
}

#[cfg(test)]
thread_local! {
    /// Test seam: the session reads adoption uses on this thread, in place of the real ones.
    pub(super) static LOGIN_READS: std::cell::Cell<Option<LoginReads>> = const { std::cell::Cell::new(None) };
}

/// Whether a daemon in session `daemon`, with `login` the login at the screen now, ends instead
/// of adopts a host in session `host`: only when the daemon is that login and the host is not in
/// it. An unknown never ends a host, and a daemon outside the current login has no better place
/// to run it.
pub(super) fn ends_for_login(daemon: Option<u32>, login: Option<u32>, host: Option<u32>) -> bool {
    matches!((daemon, login, host), (Some(daemon), Some(login), Some(host)) if daemon == login && host != login)
}

/// The login at the screen and the host's session, when the host at `host_pid` must end
/// ([`ends_for_login`]). Blocking.
fn other_login(reads: LoginReads, host_pid: u32) -> Option<(u32, u32)> {
    let (daemon, login) = (reads.login_now)()?;
    let host = (reads.session_of)(host_pid)?;
    ends_for_login(Some(daemon), Some(login), Some(host)).then_some((login, host))
}

impl Hub {
    /// At adoption, under the chat's spawn lock: `record`'s host, when it is proven live and runs
    /// in another login than this daemon, which is the login at the screen (module docs), is
    /// ended, not adopted. None when it is adopted as before; else whether it ended. Only a live
    /// host's pid is read: a dead one's pid may be another process now. One that did not end is
    /// marked unadoptable, as a cleared grant's host that did not end (`end_cleared_host`): its
    /// agent cannot read the keychain, so no turn would work through it. The caller holds it
    /// (`hold_unresolved`) where the cleared path does, and the chat's next prompt tries the end
    /// again (`reach_or_start`).
    pub(super) async fn end_host_of_other_login(
        &self,
        session: &Arc<Session>,
        dir: &Path,
        record: &agent_host::HostRecord,
    ) -> Option<bool> {
        let reads = LoginReads::now();
        let (live_dir, id, nonce, pid) = (
            dir.to_owned(),
            record.session_id.clone(),
            record.start_nonce.clone(),
            record.host_pid,
        );
        // bare blocking (daemon): a lock probe, a cached launchd read and a task_info, per host
        let (login, host) = tokio::task::spawn_blocking(move || {
            let live = agent_host::liveness(&live_dir, &id, &nonce) == Liveness::Live;
            live.then(|| other_login(reads, pid)).flatten()
        })
        .await
        .ok()
        .flatten()?;
        let ended = super::hosts::end_host_blocking(
            dir.to_owned(),
            record.session_id.clone(),
            Some(record.start_nonce.clone()),
            Some(record.host_pid),
        )
        .await;
        tracing::warn!(
            session = %session.id,
            login_session = login,
            host_session = host,
            ended,
            "agent host runs in another login session, which cannot read the login keychain: not adopted; the next prompt starts it in this one"
        );
        if ended {
            agent_host::remove_artifacts(dir, record);
            self.hosts_changed(None);
            self.append(session, "mux", "host_ended", json!({"reason": "login_ended"}));
        } else {
            self.mark_unadoptable(session, json!({"reason": "login_ended"}));
        }
        Some(ended)
    }
}
