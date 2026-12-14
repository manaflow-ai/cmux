//! Watches a task's completion and shares the watch with callers waiting for output.

use super::*;
use crate::hub::bg_tasks::START_WAIT;

impl Hub {
    /// Watches task `record` of folder `dir` and, once its runner is gone, logs its ended row in
    /// the process registry (`bg_registry.rs`) and sends its end to its chat ([`Hub::bg_notify`],
    /// a task with `notify`). Outside a runtime it watches nothing.
    pub(in crate::hub) fn bg_watch(self: &Arc<Self>, dir: &Path, record: &Record) {
        let Ok(handle) = tokio::runtime::Handle::try_current() else { return };
        let lock = bg_run::lock_path(dir, &record.id);
        let (dir, id) = (dir.to_owned(), record.id.clone());
        let session = record.session_id.clone();
        // Weak: a watch never keeps a dropped hub alive, and a dropped hub sends nothing.
        let hub = Arc::downgrade(self);
        let owner = Arc::as_ptr(self) as usize;
        // A stopping hub sends nothing (`bg_notify`), so it no longer holds the watch.
        let alive = hub.clone();
        let alive = move || alive.upgrade().is_some_and(|h| !h.stopping.load(Ordering::SeqCst));
        watcher().watch(lock, owner, record.session_id.clone(), alive, move || {
            handle.spawn(async move {
                if let Some(hub) = hub.upgrade() {
                    // Off the runtime's workers: a publish takes its chat's lock, writes the log,
                    // and waits to try again when the log refused the end (`bg_registry.rs`).
                    let ended = hub.clone();
                    let (d, s, i) = (dir.clone(), session.clone(), id.clone());
                    let _ = tokio::task::spawn_blocking(move || {
                        ended.bg_ended_until_logged(&d, &s, &i)
                    })
                    .await;
                    hub.bg_notify(&dir, &session, &id).await;
                }
            });
        });
    }

    /// Shares the task's existing liveness watch with a bounded output request.
    pub(crate) async fn bg_wait_for_output(
        self: &Arc<Self>,
        session: &Session,
        id: &str,
        bound: std::time::Duration,
    ) -> Result<(), crate::rpc::RpcError> {
        let (dir, record) = self.bg_record(session, id)?;
        if record.ended_at.is_some() || bg_gone(&dir, id) {
            return Ok(());
        }
        let path = bg_run::lock_path(&dir, id);
        let owner = Arc::as_ptr(self) as usize;
        let receiver = watcher().subscribe(&path, owner).or_else(|| {
            // The daemon may have just adopted the task, before its startup pass watches it.
            self.bg_watch(&dir, &record);
            watcher().subscribe(&path, owner)
        });
        if let Some(mut receiver) = receiver {
            // Removing the watch on exit, purge or daemon shutdown closes the channel.
            let _ = tokio::time::timeout(bound, receiver.changed()).await;
        }
        Ok(())
    }
}

/// How long a stop waits for the task's runner to exit: its two graces and 10 s.
pub(in crate::hub) const STOP_WAIT: std::time::Duration =
    std::time::Duration::from_secs(bg_run::GRACE.as_secs() * 2 + START_WAIT.as_secs());
/// How often that wait looks at the lock.
const STOP_POLL_INTERVAL: std::time::Duration = std::time::Duration::from_millis(50);

/// Whether the task's runner is surely gone: its lock is free or missing. A lock that cannot be
/// probed proves nothing, so it never counts. Counts and lists ask the folder's look instead
/// (`BgTask::gone`, `bg_folder.rs`), which keeps the answer; a stop's wait and a sweep ask here.
pub(in crate::hub) fn bg_gone(dir: &std::path::Path, id: &str) -> bool {
    #[cfg(unix)]
    {
        matches!(
            crate::agent_host::liveness_of(&bg_run::lock_path(dir, id)),
            crate::agent_host::Liveness::Dead
        )
    }
    #[cfg(not(unix))]
    {
        let _ = (dir, id);
        true
    }
}

/// Waits until the task's runner exited (nothing holds its lock), at most [`STOP_WAIT`]: a
/// non-blocking look every [`STOP_POLL_INTERVAL`], so no thread or descriptor outlives the wait.
pub(in crate::hub) async fn bg_wait_gone(dir: &std::path::Path, id: &str) -> bool {
    let deadline = tokio::time::Instant::now() + STOP_WAIT;
    while !bg_gone(dir, id) {
        if tokio::time::Instant::now() >= deadline {
            return false;
        }
        tokio::time::sleep(STOP_POLL_INTERVAL).await;
    }
    true
}
