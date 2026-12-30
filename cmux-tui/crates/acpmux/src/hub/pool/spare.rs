//! Spares: one hidden session per harness this machine used, of the shape of
//! that harness's newest session and in its folder, so the next new session
//! of the harness (`acpmux ensure`, a Cloud chat's first start) takes a
//! running agent instead of paying the cold start (spawn, the harness's own
//! start, `initialize`, the harness session). It is the pool's third role
//! (`policy::Role::Spare`) and lives under the pool's rules: hidden, matched
//! by the exact key, ended at shutdown, under the RSS cap, never for a
//! remote-origin chain.
//!
//! Why the whole session and not a bare process waiting for its folder: the
//! harness command carries the session's id and name in its environment, its
//! process starts in the session's folder, and Claude Code takes its session
//! id on its command line, so nothing safe can be started before the folder
//! is known. The folder the harness's last session used is the guess; a
//! machine whose chats always start in one folder (a Cloud machine's home
//! folder) always hits.
//!
//! Lifecycle: a person's new session of a harness wants a spare of its shape
//! (`spare_note_used`), which replaces that harness's spare in another folder;
//! taking it leaves the entry empty and the taking session's own creation
//! wants it again, so the spare refills in the background. It exits after
//! `pool.spareIdleMinutes` (default 60) unused; a machine that never ran a
//! harness never gets one. The harnesses used are remembered in
//! `<acpmux home>/pool-spares.json`, so a restarted daemon (a resumed or
//! freshly booted Cloud machine) starts them again once startup is done
//! (`restore_spares`). A spare whose agent died is removed at the pool's next
//! RSS tick (`spare_replace_dead`) and started again by the spare worker, in its
//! harness's newest shape. A spare that idled out (or a config reload drained) starts
//! again when the person is back: the first request on the person's own connection (the app's
//! pane, or a connection that proved the person key; never a script's, an agent's or a remote
//! one) that finds a remembered harness without a spare wants it (`spare_on_person_request`),
//! so a daemon relaunched while the person was away has one ready for their next new chat. The
//! idle exit keeps its meaning: an unused spare still ends after `pool.spareIdleMinutes`, and
//! nothing starts it again until the person shows up. A spare the RSS cap ended is held: only
//! the person's next session of its harness starts it again, and the daemon's own spare starts
//! are rate limited per harness (`spare_guard.rs`), so many harnesses under a small cap settle
//! instead of looping start, evict, start. Only a session that could have taken a pooled agent
//! (no env, route, disallowed tools or extra folders of its own) is remembered,
//! with its model request. Off with `pool.spare: false` or
//! `ACPMUX_SPARE_HARNESS=0` in the daemon's environment.

use super::spare_guard::{Start, Verdict};
use super::*;

/// A remembered harness older than this starts no spare at daemon start.
const RECENT: Duration = Duration::from_secs(7 * 24 * 3600);
const FILE: &str = "pool-spares.json";
/// A spare a person request wanted and the pool refused (off, over the RSS cap, no spec) is
/// tried again by a person request no sooner than this, so the app's requests never redo it.
const PRESENCE_RETRY: Duration = Duration::from_secs(60);

/// One remembered harness in `pool-spares.json`.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Remembered {
    pub harness: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preset: Option<String>,
    pub cwd: PathBuf,
    /// The session's model request: part of the spawn for a harness that takes its model there.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    pub used_at_ms: u64,
}

#[derive(Debug, Default, serde::Serialize, serde::Deserialize)]
struct SpareFile {
    #[serde(default)]
    spares: Vec<Remembered>,
}

fn file_path() -> PathBuf {
    crate::config::home().join(FILE)
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0)
}

/// `list` with `entry` as its harness's one remembered shape, unless a newer one is there.
pub(super) fn remember(list: &mut Vec<Remembered>, entry: Remembered) {
    if list.iter().any(|r| r.harness == entry.harness && r.used_at_ms > entry.used_at_ms) {
        return;
    }
    list.retain(|r| r.harness != entry.harness);
    list.push(entry);
}

/// `list` after a reserve in `folder` (`Hub::spare_home_shapes`): each of `given` remembered in
/// `folder` as used at `now_ms`, and each remembered shape in another home chat's folder under
/// `home` moved to `folder`, keeping its use time (so it ages out as it did).
pub(super) fn home_shapes(
    list: &mut Vec<Remembered>,
    home: &Path,
    folder: &Path,
    given: Vec<super::reserved::HomeShape>,
    now_ms: u64,
) {
    for r in list.iter_mut() {
        if r.cwd != folder && super::reserved::is_home_chat_folder(home, &r.cwd) {
            r.cwd = folder.to_path_buf();
        }
    }
    for s in given {
        remember(
            list,
            Remembered {
                harness: s.harness,
                preset: s.preset,
                cwd: folder.to_path_buf(),
                model: s.model,
                used_at_ms: now_ms,
            },
        );
    }
}

/// Whether `cwd` lives inside an ephemeral system temp folder (`/tmp`, `/private/tmp`,
/// `/var/tmp`, macOS `/var/folders/.../T`, or `std::env::temp_dir()`). Remembering ephemeral
/// test/scratch directories in `pool-spares.json` spawns spares for one-off test harnesses and
/// drives pool RSS-cap evictions of the person's real harnesses.
pub(super) fn is_ephemeral_cwd(cwd: &Path) -> bool {
    let temp = std::env::temp_dir();
    if cwd == temp || cwd.starts_with(&temp) {
        return true;
    }
    let s = cwd.to_string_lossy();
    let matches_prefix = |p: &str| s == p || s.strip_prefix(p).is_some_and(|r| r.starts_with('/'));
    if matches_prefix("/tmp")
        || matches_prefix("/private/tmp")
        || matches_prefix("/var/tmp")
        || matches_prefix("/private/var/tmp")
    {
        return true;
    }
    let var_folders =
        s.strip_prefix("/private/var/folders/").or_else(|| s.strip_prefix("/var/folders/"));
    var_folders.is_some_and(|rest| rest.contains("/T/") || rest.ends_with("/T"))
}

/// The remembered shapes still recent at `now_ms` and not pointing at ephemeral temp directories.
pub(super) fn recent(list: &[Remembered], now_ms: u64) -> Vec<Remembered> {
    let window = u64::try_from(RECENT.as_millis()).unwrap_or(u64::MAX);
    list.iter()
        .filter(|r| now_ms.saturating_sub(r.used_at_ms) <= window && !is_ephemeral_cwd(&r.cwd))
        .cloned()
        .collect()
}

/// The recent remembered shapes at `now_ms` whose harness has no spare (`has_spare`): warming
/// and ready spares both count, so a spare is never wanted twice.
pub(super) fn missing(
    list: &[Remembered],
    now_ms: u64,
    has_spare: impl Fn(&str) -> bool,
) -> Vec<Remembered> {
    recent(list, now_ms).into_iter().filter(|r| !has_spare(&r.harness)).collect()
}

/// The person's recent shapes in this machine's `pool-spares.json` (`acpmux spare-shapes`):
/// newest first, at most 4, folders left out. One reader with the Mac app's (cmux-cloud-start-core
/// `spare_shapes`, which builds the Cloud machine's `warm-home --shape` command from them).
pub fn person_spare_shapes() -> Vec<Value> {
    cmux_cloud_start_core::spare_shapes::read(
        &crate::config::home(),
        now_ms(),
        std::env::var(cmux_cloud_start_core::spare_shapes::SWITCH).ok().as_deref(),
    )
    .into_iter()
    .filter_map(|s| serde_json::to_value(s).ok())
    .collect()
}

fn read_file(path: &Path) -> Vec<Remembered> {
    std::fs::read(path)
        .ok()
        .and_then(|b| serde_json::from_slice::<SpareFile>(&b).ok())
        .map(|f| f.spares)
        .unwrap_or_default()
}

fn write_file(path: &Path, spares: Vec<Remembered>) -> std::io::Result<()> {
    static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let bytes = serde_json::to_vec(&SpareFile { spares }).map_err(std::io::Error::other)?;
    let n = SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = path.with_extension(format!("json.{}.{n}.tmp", std::process::id()));
    crate::home_fs::write(&tmp, bytes)?;
    crate::home_fs::rename(&tmp, path).inspect_err(|_| {
        let _ = crate::home_fs::remove_file(&tmp);
    })
}

impl Hub {
    async fn spare_enabled(&self) -> bool {
        self.config.read().await.pool.spare_enabled() && self.pool_enabled().await
    }

    /// The remembered shapes, read from `pool-spares.json` on first use, after `change`.
    /// Blocking (the first read, and a write when `change` changed something).
    fn spares_with(&self, change: impl FnOnce(&mut Vec<Remembered>)) -> Vec<Remembered> {
        let _file = lock(&self.pool.spare_file);
        let (list, changed) = {
            let mut g = lock(&self.pool.spares);
            let list = g.get_or_insert_with(|| read_file(&file_path()));
            let before = list.clone();
            change(list);
            list.retain(|r| !is_ephemeral_cwd(&r.cwd));
            (list.clone(), *list != before)
        };
        if changed && let Err(e) = write_file(&file_path(), list.clone()) {
            tracing::debug!("{FILE}: {e}");
        }
        list
    }

    /// A person's local session of `harness`/`preset` that could have taken a pooled agent was
    /// created in `cwd`: remember the shape and keep a spare of it (replacing that harness's
    /// spare in another folder).
    pub(super) fn spare_note_used(
        self: &Arc<Self>,
        harness: &str,
        preset: Option<String>,
        cwd: PathBuf,
        model: Option<String>,
    ) {
        // Never pooled (`pool_want_checked`), so never remembered: a remembered harness with no
        // spare is asked for again and again.
        if harness == crate::ollama::PROFILE || is_ephemeral_cwd(&cwd) {
            return;
        }
        let hub = self.clone();
        let entry =
            Remembered { harness: harness.to_owned(), preset, cwd, model, used_at_ms: now_ms() };
        tokio::spawn(async move {
            if !hub.spare_enabled().await {
                return;
            }
            let mut entry = entry;
            // A home chat took its reserved folder: its harness's spare waits in the next one,
            // which the next home chat takes (`reserved.rs`, personal spares).
            if crate::config::spare_personal_enabled()
                && let Some(home) = dirs::home_dir()
                && super::reserved::is_home_chat_folder(&home, &entry.cwd)
                && let Ok(Some(next)) = tokio::task::spawn_blocking(move || {
                    super::reserved::ensure_folder_serial(&home)
                })
                .await
            {
                entry.cwd = next;
            }
            let harness = entry.harness.clone();
            let h = hub.clone();
            let Ok(list) =
                tokio::task::spawn_blocking(move || h.spares_with(|l| remember(l, entry))).await
            else {
                return;
            };
            // The newest shape, so two quick sessions never leave the older one's spare.
            if let Some(r) = list.into_iter().find(|r| r.harness == harness) {
                hub.spare_want(r, Start::Used).await;
            }
        });
    }

    /// Want the spare for this shape (its start runs in the background), when the guard lets
    /// `who` start it (`spare_guard.rs`). Returns whether it was wanted.
    async fn spare_want(self: &Arc<Self>, r: Remembered, who: Start) -> bool {
        let Remembered { harness, preset, cwd, model, .. } = r;
        let shape = if dirs::home_dir()
            .is_some_and(|home| super::reserved::is_home_chat_folder(&home, &cwd))
        {
            PrewarmShape {
                claude_auth: lock(&self.pool.reserved_claude_auth).clone(),
                ..PrewarmShape::default()
            }
        } else {
            PrewarmShape::default()
        };
        match self.pool_spec_in(Some(harness.clone()), preset, cwd, Some(model), &shape).await {
            Ok(spec) if self.spare_admit(&spec.key, who) => {
                // A person's new session wants its spare again: one refill per session, paced
                // by them, never a loop of the daemon's own (`breaker.rs` `admit_paced`).
                if who == Start::Used {
                    self.pool_want_paced(Role::Spare, spec).await;
                } else {
                    self.pool_want(Role::Spare, spec).await;
                }
                true
            }
            Ok(_) => false,
            Err(e) => {
                tracing::debug!(%harness, "no spare: {}", e.message);
                false
            }
        }
    }

    /// May a spare of `key` start, wanted by `who`? An entry already holding or starting `key`
    /// is only kept (no start, nothing counted). A spare the RSS cap ended waits for the person's
    /// next session of its harness, and the daemon's own starts are rate limited per harness, so
    /// no start, evict, start loop can run (`spare_guard.rs`).
    fn spare_admit(&self, key: &PoolKey, who: Start) -> bool {
        if lock(&self.pool.pool).holds(key) {
            return true;
        }
        let now = lock(&self.clock).now();
        let harness = &key.harness;
        match lock(&self.pool.spare_guard).admit(harness, who, now) {
            Verdict::Start => true,
            Verdict::Held => {
                tracing::debug!(%harness, "no spare: the RSS cap ended it and the harness was not used since");
                false
            }
            Verdict::Tripped { first } => {
                if first {
                    tracing::warn!(
                        %harness,
                        max = super::spare_guard::MAX_STARTS,
                        window_s = super::spare_guard::WINDOW.as_secs(),
                        "spare starts for this harness hit their limit; none start until the window passes"
                    );
                }
                false
            }
        }
    }

    /// Personal spares in the reserved home `folder` (`reserved.rs`): `given` (the person's
    /// harnesses and models, from the app) are remembered there, and every recent remembered
    /// shape still in an earlier home chat's folder under `home` moves there; then each wants
    /// its spare, but the one of the reserved entry's own key (`reserved`), which is warm
    /// already. Returns the keys wanted.
    pub(super) async fn spare_home_shapes(
        self: &Arc<Self>,
        home: &Path,
        folder: &Path,
        reserved: &PoolKey,
        given: Vec<super::reserved::HomeShape>,
        claude_auth: &std::collections::BTreeMap<String, String>,
    ) -> Vec<PoolKey> {
        if !self.spare_enabled().await {
            return Vec::new();
        }
        let h = self.clone();
        let (home, at) = (home.to_path_buf(), folder.to_path_buf());
        let list = tokio::task::spawn_blocking(move || {
            h.spares_with(|l| home_shapes(l, &home, &at, given, now_ms()))
        })
        .await
        .unwrap_or_default();
        let shape = PrewarmShape { claude_auth: claude_auth.clone(), ..PrewarmShape::default() };
        let mut wanted = Vec::new();
        for r in recent(&list, now_ms()).into_iter().filter(|r| r.cwd == folder) {
            let Remembered { harness, preset, cwd, model, .. } = r;
            // A harness whose model probe failed here (not signed in on this machine) would
            // only start, take a core and fail "Authentication required". One being retried
            // (checking) is skipped too, as the base skipped it on its first failure.
            if harness == crate::ollama::PROFILE || self.probe_bars_a_spare(&harness) {
                tracing::debug!(%harness, "no personal spare: its model probe failed here");
                continue;
            }
            match self.pool_spec_in(Some(harness.clone()), preset, cwd, Some(model), &shape).await {
                Ok(spec) if &spec.key == reserved => {}
                Ok(spec) if !self.spare_admit(&spec.key, Start::Auto) => {}
                Ok(spec) => {
                    tracing::info!(%harness, "a personal spare starts in the reserved home folder");
                    wanted.push(spec.key.clone());
                    self.pool_want(Role::Spare, spec).await;
                }
                Err(e) => tracing::debug!(%harness, "no personal spare: {}", e.message),
            }
        }
        wanted
    }

    /// Daemon start, once startup is done: a spare for each harness used in the last week, in the
    /// folder its newest session used (a resumed or freshly booted machine has one ready). A
    /// harness that already has a spare (a session came first) keeps it.
    pub(crate) async fn restore_spares(self: &Arc<Self>) {
        self.wait_startup().await;
        // Always: spares (or the pool) may be switched on by a config reload later; the worker
        // checks the switch each time it wakes.
        tokio::spawn(self.clone().spare_worker());
        if !self.spare_enabled().await {
            return;
        }
        let h = self.clone();
        let list =
            tokio::task::spawn_blocking(move || h.spares_with(|_| {})).await.unwrap_or_default();
        self.want_missing_spares(recent(&list, now_ms()), "a harness this machine used").await;
    }

    /// Want a spare for each shape of `shapes` whose folder exists and whose harness has none
    /// (a session or another caller may have come first). Returns whether every one of them has
    /// a spare now (warming or ready); false when the pool refused one.
    async fn want_missing_spares(self: &Arc<Self>, shapes: Vec<Remembered>, why: &str) -> bool {
        let mut all = true;
        for r in shapes {
            if !r.cwd.is_dir() || lock(&self.pool.pool).has_spare(&r.harness) {
                continue;
            }
            let harness = r.harness.clone();
            if self.spare_want(r, Start::Auto).await {
                tracing::info!(%harness, "a spare starts: {why}");
            }
            all &= lock(&self.pool.pool).has_spare(&harness);
        }
        all
    }

    /// A request on the person's own connection (`server/requests.rs` `handle_request`: the
    /// app's pane or a proven person, never a script, an agent or a remote client): the person
    /// is here, so a remembered harness whose spare idled out or was drained gets it again now,
    /// before their next new chat asks for it. Cheap when nothing is missing (two locks, no
    /// await), since every request of the app comes here; one check runs at a time, and one the
    /// pool refused waits [`PRESENCE_RETRY`]. Before startup is done `restore_spares` does this.
    pub(crate) fn spare_on_person_request(self: &Arc<Self>) {
        if !*self.startup_ready.borrow()
            || self.pool.stopping.load(Ordering::SeqCst)
            || self.stopping.load(Ordering::SeqCst)
        {
            return;
        }
        // Read at startup (`restore_spares`) or at a session's use; unread means spares are off
        // or no harness was used, and nothing is missing.
        let Some(list) = lock(&self.pool.spares).clone() else { return };
        let wanted = {
            let pool = lock(&self.pool.pool);
            missing(&list, now_ms(), |h| pool.has_spare(h))
        };
        if wanted.is_empty() {
            return;
        }
        if lock(&self.pool.spare_presence_retry_at).is_some_and(|at| std::time::Instant::now() < at)
        {
            return;
        }
        if self.pool.spare_presence_busy.swap(true, Ordering::SeqCst) {
            return;
        }
        let hub = self.clone();
        self.scope.spawn_named("spare-presence", async move {
            let all = hub.spare_enabled().await
                && hub.want_missing_spares(wanted, "the person is back").await;
            *lock(&hub.pool.spare_presence_retry_at) =
                (!all).then(|| std::time::Instant::now() + PRESENCE_RETRY);
            hub.pool.spare_presence_busy.store(false, Ordering::SeqCst);
        });
    }

    /// Ready entries whose agent died are removed (their hosts ended); each spare among them
    /// starts again, from the spare worker.
    pub(super) async fn spare_replace_dead(self: &Arc<Self>) {
        let ready: Vec<(String, Arc<ChildAgent>)> = lock(&self.pool.pool)
            .ready_mut()
            .map(|p| (p.session_id.clone(), p.child.clone()))
            .collect();
        let mut dead = Vec::new();
        for (id, child) in ready {
            if !child.is_alive().await {
                dead.push(id);
            }
        }
        if dead.is_empty() {
            return;
        }
        let (removed, restart) = {
            let mut pool = lock(&self.pool.pool);
            let mut removed = Vec::new();
            for id in &dead {
                if let Some(p) = pool.remove_ready(|p| &p.session_id == id) {
                    removed.push(p);
                }
            }
            let keys: Vec<PoolKey> = removed.iter().map(|p| p.key.clone()).collect();
            let restart: Vec<String> = pool
                .empty_spares()
                .into_iter()
                .filter(|k| keys.contains(k))
                .map(|k| k.harness)
                .collect();
            (removed, restart)
        };
        tracing::info!(count = removed.len(), "pooled agents died; they are removed");
        self.pool_end_unused(removed);
        if !restart.is_empty() {
            {
                let mut queue = lock(&self.pool.spare_restart);
                for h in restart {
                    if !queue.contains(&h) {
                        queue.push(h);
                    }
                }
            }
            self.pool.spare_wake.notify_one();
        }
    }

    /// Starts again the spares `spare_replace_dead` found dead, in the harness's newest shape.
    /// Its own task (from `restore_spares`, at daemon start), so the pool's RSS pass never awaits a pooled start: that start ends in the
    /// RSS pass, and the two futures would contain each other.
    async fn spare_worker(self: Arc<Self>) {
        loop {
            // Never on `shutdown` or `pool.stop`: their stored permits belong to the daemon's own
            // waiters. A stopping pool starts nothing (`pool_want`), and the task ends with it.
            self.pool.spare_wake.notified().await;
            if self.pool.stopping.load(Ordering::SeqCst) || self.stopping.load(Ordering::SeqCst) {
                return;
            }
            let harnesses = std::mem::take(&mut *lock(&self.pool.spare_restart));
            if !self.spare_enabled().await {
                continue;
            }
            let shapes = lock(&self.pool.spares).clone().unwrap_or_default();
            for r in shapes.into_iter().filter(|r| harnesses.contains(&r.harness)) {
                let harness = r.harness.clone();
                if self.spare_want(r, Start::Auto).await {
                    tracing::info!(%harness, "a spare whose agent died starts again");
                }
            }
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "spare_tests.rs"]
mod tests;
