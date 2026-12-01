//! Part of `Hub`. One `_acpmux/status` build shared by every caller within
//! [`STATUS_REUSE`]. On Leo's Mac (2026-11-29, 22:3xZ) one app pane asked status 548 times in
//! 10 min, each on a new connection, and each ask built the whole reply again (its host, disk
//! and agent reads, ~0.5 MB, ~650 ms busy): 358 s of daemon time per 10 min. Status now costs
//! at most one build per window, whatever the number of callers: asks that come while one is
//! built wait for that build, and asks within the window after it reuse it.
//! `{"fresh": true}` builds anew (a reader that waits for a change it just made). A session that
//! starts, closes or is purged also builds anew: a build is reused only beside the same session
//! counts, so a list read right after a close never says the closed session is still live.

use crate::hub::*;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

/// How long a built status answers later asks. Its readings are already as old or older: the
/// host's power is cached 5 s, the agents' usage once per `session_usage::MIN_INTERVAL`.
pub(crate) const STATUS_REUSE: std::time::Duration = std::time::Duration::from_secs(2);

/// `_acpmux/status` with this `true` builds anew instead of reusing a build of the last
/// [`STATUS_REUSE`].
pub(crate) const FRESH: &str = "fresh";

/// The last status build, when it started, and what its sharing saved.
#[derive(Default)]
pub(crate) struct StatusShare {
    /// Held while a build runs, so the asks that arrive then wait for it and share it.
    /// The build's start and the session counts it read ([`Hub::session_counts`]).
    last: tokio::sync::Mutex<Option<(Instant, (usize, usize), Arc<Value>)>>,
    builds: AtomicU64,
    shared: AtomicU64,
    last_build_us: AtomicU64,
}

impl StatusShare {
    /// `statusShare` of the status: builds, asks answered by a shared build, the last build's
    /// time.
    fn json(&self) -> Value {
        json!({
            "builds": self.builds.load(Ordering::Relaxed),
            "shared": self.shared.load(Ordering::Relaxed),
            "lastBuildUs": self.last_build_us.load(Ordering::Relaxed),
            "reuseMs": STATUS_REUSE.as_millis() as u64,
        })
    }
}

impl Hub {
    /// The `_acpmux/status` request: shared unless its params say `{"fresh": true}`.
    pub async fn status_ask(&self, params: &Value) -> Value {
        self.status_shared(params.get(FRESH) == Some(&Value::Bool(true))).await
    }

    /// `_acpmux/status`: the build of the last [`STATUS_REUSE`] unless `fresh`, else a new one.
    pub async fn status_shared(&self, fresh: bool) -> Value {
        let share = &self.status_share;
        let mut last = share.last.lock().await;
        let counts = self.session_counts();
        if !fresh
            && let Some((at, built_counts, built)) = last.as_ref()
            && at.elapsed() < STATUS_REUSE
            && *built_counts == counts
        {
            share.shared.fetch_add(1, Ordering::Relaxed);
            let mut v = (**built).clone();
            v["statusShare"] = share.json();
            return v;
        }
        let start = Instant::now();
        let built = Arc::new(crate::update_pending::with(self.status().await).await);
        share.builds.fetch_add(1, Ordering::Relaxed);
        share.last_build_us.store(start.elapsed().as_micros() as u64, Ordering::Relaxed);
        *last = Some((start, counts, built.clone()));
        drop(last);
        let mut v = (*built).clone();
        v["statusShare"] = share.json();
        v
    }
}
