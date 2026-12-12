//! A message's fence (`Fence`): queued, being written, written, cut or failed, and the cut that
//! ends the agent writing it (`Fence::cut_or_end`).

use super::*;

/// One message's way to its agent: queued, being written, written (its agent's own stdin has
/// it: for a hosted agent, once its host wrote it to the harness, `WRITTEN_METHOD`), cut
/// while queued (never written after), or failed (its transport closed). A family message or
/// answer is held to it (`hub/full_access_bound.rs` `hold_until_written`).
#[derive(Clone)]
pub struct Fence(pub(super) Arc<FenceState>);

pub(super) struct FenceState {
    step: tokio::sync::watch::Sender<u8>,
    /// The agent whose writer takes it (`ChildAgent::write_fenced`): the one a cut ends while
    /// it writes it (`Fence::cut_or_end`).
    pub(super) writer: std::sync::OnceLock<Writer>,
    /// A hosted writer's end that outlived its bound (`Fence::cut_or_end`), awaited again by the
    /// next try, never started twice.
    ending: std::sync::Mutex<Option<tokio::task::JoinHandle<bool>>>,
}

/// Who writes a fenced message, by an identity a cut can prove before it ends it (review 82 of
/// #23322): never a bare process id, which a reaped process gives up.
pub(super) enum Writer {
    /// A direct child: its own slot, whose lock its reaper takes too, its process group, and
    /// its stdin writer.
    Direct {
        child: std::sync::Weak<Mutex<Option<Child>>>,
        pid: Option<u32>,
        stop: Option<WriterStop>,
    },
    /// A hosted agent: its host, proven by its start nonce's live lock.
    Hosted(crate::agent_host::HostRecord),
    /// A host of this session (of every session: `None`) an adoption could not resolve
    /// (`agent_host::unresolved`).
    Unresolved(Option<String>),
}

impl std::fmt::Debug for Fence {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("Fence").field(&*self.0.step.borrow()).finish()
    }
}

impl Default for Fence {
    fn default() -> Self {
        let step = tokio::sync::watch::channel(Self::QUEUED).0;
        let (writer, ending) = (std::sync::OnceLock::new(), std::sync::Mutex::new(None));
        Self(Arc::new(FenceState { step, writer, ending }))
    }
}

impl Fence {
    pub(super) const QUEUED: u8 = 0;
    pub(super) const WRITING: u8 = 1;
    pub(super) const WRITTEN: u8 = 2;
    pub(super) const CUT: u8 = 3;
    pub(super) const FAILED: u8 = 4;

    fn step(&self, from: u8, to: u8) -> bool {
        self.0.step.send_if_modified(|s| {
            let now = *s == from;
            if now {
                *s = to;
            }
            now
        })
    }

    pub(super) fn now(&self) -> u8 {
        *self.0.step.borrow()
    }

    /// A fenced line a previous daemon handed to `host`, held again at adoption
    /// (`link::adopt_receipt`): its host has it, so only its receipt or its host's end settles
    /// it, and a cut ends that host (`Self::cut_or_end`).
    pub fn held_by_host(host: crate::agent_host::HostRecord) -> Self {
        Self::taken_by(Writer::Hosted(host))
    }

    /// What a host of `session` (of every session: `None`) an adoption could not resolve may
    /// still write (`agent_host::unresolved`): only a cut settles it, once that proves no such
    /// host lives (fail closed).
    pub fn unresolved(session: Option<String>) -> Self {
        Self::taken_by(Writer::Unresolved(session))
    }

    fn taken_by(writer: Writer) -> Self {
        let fence = Self::default();
        let _ = fence.0.writer.set(writer);
        fence.begin();
        fence
    }

    /// The writer takes it: false when it was cut, and it is dropped.
    pub fn begin(&self) -> bool {
        self.step(Self::QUEUED, Self::WRITING) || self.now() != Self::CUT
    }

    /// The writer wrote it.
    pub fn written(&self) {
        self.step(Self::WRITING, Self::WRITTEN);
    }

    /// The writer could not write it: its transport closed, so it never reaches the agent.
    pub fn failed(&self) {
        self.step(Self::WRITING, Self::FAILED);
    }

    /// Makes sure it is not written after this: false while the writer is writing it.
    pub fn cut(&self) -> bool {
        self.step(Self::QUEUED, Self::CUT) || self.now() != Self::WRITING
    }

    /// Resolves once it is written, cut or failed. A holder keeps its own `Fence`, so this
    /// never resolves only because a carrier let go of it (review 82 of #23322): every carrier
    /// settles it (a writer that stops cuts what it still queues; a host's end fails what it
    /// had, `link::settle_receipts_of`).
    pub fn settled(&self) -> impl Future<Output = ()> + use<> {
        let mut rx = self.0.step.subscribe();
        async move {
            let _ = rx.wait_for(|s| *s >= Self::WRITTEN).await;
        }
    }

    /// Whether it is settled: written, cut or failed.
    pub fn is_settled(&self) -> bool {
        self.now() >= Self::WRITTEN
    }

    /// For an answer written through a link that went down whose line its host never took (no
    /// `out` tap once the next link's replay is all logged, `ChildAgent::resend_unlogged_answers`):
    /// whether it may be sent again unchecked. Still queued: it is cut now, and a cut question is
    /// asked again under the bound now (`hub/permissions.rs` `respond_answer`), never sent again
    /// unchecked. Taken by that link's writer: its host never takes it now (it takes nothing from a
    /// replaced connection), so it failed, and may be. Failed already: may be. Cut or written: not.
    pub(super) fn lost_with_its_link(&self) -> bool {
        if self.step(Self::QUEUED, Self::CUT) {
            return false;
        }
        self.step(Self::WRITING, Self::FAILED);
        self.now() == Self::FAILED
    }

    /// Whether it was cut while queued: never written.
    pub fn is_cut(&self) -> bool {
        self.now() == Self::CUT
    }

    /// Resolves once it left the queue: its writer took it, or it was cut or settled. Only a
    /// queued message can be cut (`Self::cut`).
    pub fn taken(&self) -> impl Future<Output = ()> + use<> {
        let mut rx = self.0.step.subscribe();
        async move {
            let _ = rx.wait_for(|s| *s != Self::QUEUED).await;
        }
    }

    /// Resolves once it is cut.
    pub(super) async fn was_cut(&self) {
        let _ = self.0.step.subscribe().wait_for(|s| *s == Self::CUT).await;
    }

    /// [`Self::cut`], and while its writer has it, that agent ends first, within about
    /// `budget` per step and never through a chat's agent slot (review 81 of #23322): a direct
    /// child's writer stops, then its group is signalled only while its leader is unreaped under
    /// its slot's lock; a hosted one by its host's start nonce and live lock
    /// (`terminate_unadoptable`), one try at a time, each bounded (review 87). True once
    /// the message can not reach the agent after this; false when that is not proven in time,
    /// and the caller, which must not let go before it is proven, tries again.
    pub async fn cut_or_end(&self, budget: std::time::Duration) -> bool {
        if self.cut() {
            return true;
        }
        match self.0.writer.get() {
            Some(Writer::Direct { child, pid, stop }) => {
                let ended = end_direct(child, *pid, stop.as_ref(), budget).await;
                if ended {
                    self.failed();
                }
                ended
            }
            Some(Writer::Hosted(record)) => {
                let running = self.0.ending.lock().unwrap_or_else(|e| e.into_inner()).take();
                let mut ending = running.unwrap_or_else(|| end_hosted(record.clone()));
                let Ok(ended) = tokio::time::timeout(budget * 4, &mut ending).await else {
                    *self.0.ending.lock().unwrap_or_else(|e| e.into_inner()) = Some(ending);
                    return false;
                };
                let ended = ended.unwrap_or(false);
                if ended {
                    crate::agent_host::link::settle_receipts_of(&record.start_nonce);
                }
                ended
            }
            Some(Writer::Unresolved(session)) => {
                let running = self.0.ending.lock().unwrap_or_else(|e| e.into_inner()).take();
                let mut ending = running.unwrap_or_else(|| end_unresolved(session.clone()));
                let Ok(ended) = tokio::time::timeout(budget * 4, &mut ending).await else {
                    *self.0.ending.lock().unwrap_or_else(|e| e.into_inner()) = Some(ending);
                    return false;
                };
                let ended = ended.unwrap_or(false);
                if ended {
                    self.failed();
                }
                ended
            }
            None => false,
        }
    }
}

/// Ends the direct child behind `child` (`Fence::cut_or_end`): its writer stops, so nothing more
/// of the message reaches its stdin; then its process group is signalled only while its leader
/// is unreaped and its slot is locked, so the group is still its own.
async fn end_direct(
    child: &std::sync::Weak<Mutex<Option<Child>>>,
    pid: Option<u32>,
    stop: Option<&WriterStop>,
    budget: std::time::Duration,
) -> bool {
    // On every platform, and also when its leader is gone and a descendant kept its stdin
    // (review 87 of #23322).
    if let Some(stop) = stop {
        stop.abort.abort();
        let mut ended = stop.ended.clone();
        if tokio::time::timeout(budget, ended.wait_for(|e| *e)).await.is_err() {
            return false;
        }
    }
    // The agent is gone: its child was killed when it went (`kill_on_drop`).
    let Some(slot) = child.upgrade() else { return true };
    // Its reaper holds the slot while it reaps (`wait_exit`), at most its own bound.
    let Ok(mut slot) = tokio::time::timeout(budget * 2, slot.lock()).await else { return false };
    let Some(child) = slot.as_mut() else { return true };
    // Exited (now reaped): its group may be another's now, so it is not signalled; its writer
    // stopped above, so a descendant that kept its stdin gets nothing more of the message. A
    // failed check proves neither, so the caller tries again (review 87).
    match child.try_wait() {
        Ok(Some(_)) => return true,
        Ok(None) => {}
        Err(_) => return false,
    }
    #[cfg(unix)]
    if let Some(pg) = pid {
        // SAFETY: its leader is unreaped and its slot is locked here, so the group is its own.
        unsafe { libc::killpg(pg as i32, libc::SIGKILL) };
    }
    #[cfg(not(unix))]
    let _ = pid;
    let _ = child.start_kill();
    tokio::time::timeout(budget, child.wait()).await.is_ok()
}

/// Ends the host behind `record` (`Fence::cut_or_end`) by its start nonce: proven by its live
/// lock (`terminate_unadoptable`), with its harness. Its caller bounds the wait.
/// [`crate::agent_host::unresolved::end_unresolved`], off the runtime.
fn end_unresolved(session: Option<String>) -> tokio::task::JoinHandle<bool> {
    tokio::task::spawn_blocking(move || {
        crate::agent_host::unresolved::end_unresolved(session.as_deref())
    })
}

fn end_hosted(record: crate::agent_host::HostRecord) -> tokio::task::JoinHandle<bool> {
    tokio::task::spawn_blocking(move || {
        for dir in crate::agent_host::live_lock_dirs(&record) {
            if crate::agent_host::live_lock_exists(&dir, &record.session_id, &record.start_nonce) {
                return crate::agent_host::terminate_unadoptable(
                    &dir,
                    &record.session_id,
                    Some(&record.start_nonce),
                    Some(record.host_pid),
                )
                .unwrap_or(false);
            }
        }
        // No live lock: the host ended and its lock went with it.
        true
    })
}
