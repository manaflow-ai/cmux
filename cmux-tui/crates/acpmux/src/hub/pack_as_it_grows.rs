//! Part of `Hub` (a child of `transfer_history.rs`). A chat's session pack is kept current as its
//! log grows (RFD 0075, "acpmux packs as it appends"): each time the log passes another 4 MiB
//! ([`crate::store::GROWN_EVERY`]), the chat's pack store (`history-pack` in its folder) seals the
//! segment that filled and its manifest names it. A move's export then finds every sealed segment
//! already there and encodes only the open tail, a few hundred milliseconds, not the 2 to 3 s a
//! 30 MB log takes from nothing.
//!
//! Leo, 2026-11-23: "likewise, i want ultra good compression and being able to rapidly partially
//! decompact or wahteer the heck".
//!
//! Off the append path. The store calls a hook from the append that took a log segment past a
//! multiple of 4 MiB (two divisions on every append, the hook once per 4 MiB): it only puts the
//! chat's id in [`Hub::pack_grown`] and wakes the worker ([`Hub::pack_as_it_grows_worker`]). The
//! worker takes the set and, on a thread of its own at the lowest CPU priority, packs one chat
//! after another, every chunk encoded on that thread ([`pack::with_encode_workers`]). No append
//! waits for it, and no lock an append takes is held while it encodes: it holds only the chat's
//! [`PackTurn`], which only packs take.
//!
//! One thread, not one a core: a thread a pack spawns starts at the process's priority, not the
//! lowered one, so the seals' zstd level-19 workers ran a core each at normal priority, and an
//! idle NIGHTLY daemon sat at 100-180% CPU sealing chats that agents were writing to
//! (cmux#85724). A move's export, which a person waits for, still encodes on every core.
//!
//! What a seal packs is the lines an export packs ([`Hub::write_lines`]): records through the
//! chat's last stored seq, after [`Hub::display_logged`]. The first seal of a chat in a daemon's
//! life is a whole [`pack::pack`], which checks every sealed segment the store holds against the
//! log (BLAKE3, about 4 ms a segment) and encodes from the first that differs, unless an earlier
//! daemon of the same build kept its trust in them at the log's stamp (`pack_trust.rs`). After
//! it, while the log's stamp ([`Store::log_stamp`]: a count of rewrites of lines already
//! written) stays the same, a seal reads only the records after the last sealed segment's last
//! seq and extends the pack from there ([`pack::pack_after`]): its cost is the 4 MiB that filled and the open tail,
//! whatever the log's length. A rewritten log (retention, a history that arrived) changes the
//! stamp, and the next seal is a whole pack again.
//!
//! A chat that awaits its history (`transfer-history-pending.json`), moved away, or was purged
//! is not packed: its log here is not the chat's whole log. Nothing here changes the log, the
//! cold archive (`store/cold.rs`) or cold segments; the pack is a second copy, about a twelfth
//! of the log's size, in the chat's folder, and goes with it.
//!
//! Each seal also encodes the open tail, and the next names new chunks in its place, so after a
//! seal the store removes every chunk no manifest names that is older than [`sweep_grace`]
//! ([`pack::Store::sweep_unnamed`]). Before that, a chat's pack kept every tail it ever sealed,
//! and a long chat's `history-pack` held about twice what its manifest named.
//!
//! `ACPMUX_PACK_AS_IT_GROWS=0` turns it off (nothing is installed; a pack is then made only at
//! a move, as before).
//!
//! Stop condition: the worker is a task of the hub's scope and ends when the daemon shuts down
//! (the scope's close cancels it; `shutdown.rs` also wakes it, and it finds the shutdown begun;
//! a round checks it between chats) or the hub is gone; it holds the hub weakly between wakes.

use super::*;

/// Whether the worker runs: unless `ACPMUX_PACK_AS_IT_GROWS` is `0`, `false` or `off`.
fn enabled() -> bool {
    !matches!(
        std::env::var("ACPMUX_PACK_AS_IT_GROWS").ok().as_deref().map(str::trim),
        Some("0" | "false" | "off")
    )
}

/// How old a chunk no manifest names must be before a seal removes it: a move's export or a
/// peer that read the manifest before this seal may still ask for a tail it named. Zero under
/// test, so a test sees the store right after a seal.
fn sweep_grace() -> std::time::Duration {
    if test_sizes() { std::time::Duration::ZERO } else { std::time::Duration::from_secs(3600) }
}

/// Minimum time between unnamed-chunk sweeps of the same chat's pack store. With a 1-hour
/// [`sweep_grace`], walking all 256 chunk shard directories on every 4 MiB seal cannot delete
/// recent tails and only burns directory-scan syscalls; once per 15 minutes bounds orphan growth
/// while cutting seal filesystem work. Zero under test so tests observe immediate sweeps.
pub(super) fn sweep_interval() -> std::time::Duration {
    sweep_grace() / 4
}

/// What one seal of a chat did.
#[derive(Debug)]
pub(in crate::hub) struct Sealed {
    /// The pack's manifest after it.
    pub manifest: pack::Manifest,
    pub stats: pack::PackStats,
    /// Whether it extended the pack from its sealed end (else it was a whole pack).
    pub extended: bool,
}

impl Hub {
    /// Installs the store's hook and starts the worker (module docs); `None` when it is off.
    /// The hub's scope owns it: its close at shutdown ends it, as the shutdown check does.
    pub fn pack_as_it_grows_worker(
        self: &Arc<Self>,
    ) -> Option<tokio::task::JoinHandle<Option<()>>> {
        if !enabled() {
            return None;
        }
        let (set, wake) = (self.pack_grown.clone(), self.pack_grown_wake.clone());
        self.store.on_log_grown(Arc::new(move |id: &str| {
            set.lock().unwrap_or_else(|e| e.into_inner()).insert(id.to_owned());
            wake.notify_one();
        }));
        let hub = Arc::downgrade(self);
        let (set, wake) = (self.pack_grown.clone(), self.pack_grown_wake.clone());
        Some(self.scope.spawn_until_cancelled("pack-as-it-grows", async move {
            loop {
                wake.notified().await;
                let Some(hub) = hub.upgrade() else { return };
                if hub.shutting_down() {
                    return;
                }
                let ids = std::mem::take(&mut *set.lock().unwrap_or_else(|e| e.into_inner()));
                if ids.is_empty() {
                    continue;
                }
                let (done, ended) = oneshot::channel::<()>();
                let asked = ids.clone();
                // A thread of its own, not the blocking pool: its priority is lowered for good.
                let spawned =
                    std::thread::Builder::new().name("acpmux-pack-grow".into()).spawn(move || {
                        lower_this_thread();
                        pack::with_encode_workers(1, || hub.pack_round(ids));
                        let _ = done.send(());
                    });
                match spawned {
                    Ok(_) => {
                        let _ = ended.await;
                    }
                    Err(error) => {
                        // Kept for the next wake, so these chats do not wait for their logs to
                        // pass another mark.
                        set.lock().unwrap_or_else(|e| e.into_inner()).extend(asked);
                        tracing::warn!("chat packs not sealed (kept for the next round): {error}");
                    }
                }
            }
        }))
    }

    /// One round over `ids`, one chat after another.
    fn pack_round(&self, ids: std::collections::BTreeSet<String>) {
        for id in ids {
            if self.shutting_down() {
                return;
            }
            match self.seal_pack(&id) {
                Ok(Some(sealed)) => tracing::debug!(
                    session = %id,
                    "chat pack sealed: {} segments, {} of {} bytes encoded, extended {}",
                    sealed.manifest.segments.len(),
                    sealed.stats.encoded_bytes,
                    sealed.stats.raw_bytes,
                    sealed.extended,
                ),
                Ok(None) => {}
                Err(error) => tracing::warn!(session = %id, "chat pack not sealed: {error:#}"),
            }
        }
    }

    /// Brings chat `id`'s pack up to its log (module docs). `None` when the chat is not one
    /// packed here.
    pub(in crate::hub) fn seal_pack(&self, id: &str) -> anyhow::Result<Option<Sealed>> {
        // The turn comes first, so a seal already running for this chat cannot put back the
        // entry this one drops below.
        let _turn = PackTurn::take(id);
        let session = self.sessions.lock().unwrap_or_else(|e| e.into_inner()).get(id).cloned();
        let Some(session) = session else {
            self.forget_pack_trust(id);
            return Ok(None);
        };
        if session.purged.load(Ordering::SeqCst)
            || session.read_meta(|m| m.moved_to.is_some())
            || self.history_awaited(id).is_some()
        {
            // Its entry goes with it: a purged or moved chat's id is not kept for the daemon's
            // life, and a chat that comes back (a history that arrived) is packed whole.
            self.forget_pack_trust(id);
            return Ok(None);
        }
        // Every record stored by now; one whose append is under way waits for the next seal.
        let through = session.read_meta(|m| m.last_seq);
        if through == 0 {
            return Ok(None);
        }
        let opened = self.pack_store(id).and_then(|store| Ok((store, self.store.log_stamp(id)?)));
        let (store, stamp) = match opened {
            Ok(opened) => opened,
            Err(error) => {
                // As any failed seal below: the next one trusts nothing.
                self.forget_pack_trust(id);
                return Err(error);
            }
        };
        // Trusted by this daemon or kept by an earlier one (`pack_trust.rs`).
        let checked = self.pack_trusted(id, &store, stamp);
        // A gone daemon's scratch first: one cut short by a relaunch is not left behind.
        super::pack_trust::sweep_pack_work_in(store.root());
        let work = PackScratch(super::pack_trust::pack_work_dir(store.root()));
        let sealed = (|| -> anyhow::Result<Sealed> {
            if checked
                && let Some(extended) = self.extend_pack(&session, through, &store, &work.0)?
            {
                return Ok(extended);
            }
            let (manifest, stats, _) = self.pack_through(&session, through, &store, &work.0)?;
            Ok(Sealed { manifest, stats, extended: false })
        })();
        drop(work);
        if sealed.is_err() {
            // Whatever failed, the next seal trusts nothing: it packs whole and re-verifies.
            self.forget_pack_trust(id);
        }
        let sealed = sealed?;
        self.trust_pack(id, &store, stamp, &sealed.manifest);
        // The tails earlier seals encoded and this manifest no longer names (module docs).
        // Throttled to `sweep_interval()` so every 4 MiB seal does not walk all 256 chunk shard
        // dirs when `sweep_grace()` is 1 hour; also reuses `&sealed.manifest` in memory.
        if pack_sweep_due(store.root(), sweep_interval()) {
            match store.sweep_unnamed_with_manifest(
                std::time::SystemTime::now() - sweep_grace(),
                &sealed.manifest,
            ) {
                Ok(swept) => {
                    note_pack_swept(store.root());
                    if swept.chunks > 0 {
                        tracing::debug!(
                            session = %id,
                            "chat pack: {} unnamed chunks removed ({} bytes)",
                            swept.chunks,
                            swept.bytes
                        );
                    }
                }
                Err(error) => tracing::warn!(session = %id, "chat pack not swept: {error}"),
            }
        }
        Ok(Some(sealed))
    }

    /// The pack in `store` extended from its last sealed segment with the records after it
    /// through `through`, or `None` when it has no sealed segment to extend from.
    fn extend_pack(
        &self,
        session: &Session,
        through: u64,
        store: &pack::Store,
        work: &Path,
    ) -> anyhow::Result<Option<Sealed>> {
        let Some(manifest) = pack::Manifest::load(store, &session.id).map_err(pack_error)? else {
            return Ok(None);
        };
        let last = manifest.segments.iter().take_while(|s| s.sealed).last();
        let Some((line, Some((_, seq)))) = last.map(|s| (s.line + s.lines, s.seq)) else {
            return Ok(None);
        };
        crate::home_fs::create_dirs(work)?;
        let lines = work.join("tail.ndjson");
        let (last, _) = self.write_lines(session, seq, through, &lines)?;
        // As a whole pack checks: a log that ends before `through` is not recorded as sealed
        // through it.
        if last != through {
            let _ = crate::home_fs::remove_file(&lines);
            anyhow::bail!("the log here holds no record at seq {through} (it ends at {last})");
        }
        let params = pack::Params::default();
        let packed = pack::pack_after(store, &session.id, line, &[lines], &params);
        Ok(packed.map_err(pack_error)?.map(|(manifest, stats)| Sealed {
            manifest,
            stats,
            extended: true,
        }))
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "pack_as_it_grows_tests.rs"]
mod tests;

#[cfg(test)]
thread_local! {
    /// Set by the duress test (`duress_whole_pack_of_a_real_chat`): the sizes a daemon uses, not
    /// the small ones the other tests use to reach every branch.
    pub(in crate::hub) static PRODUCTION_SIZES: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}
/// Whether the pack uses the small test sizes: every test but the duress one.
#[cfg(test)]
pub(super) fn test_sizes() -> bool {
    !PRODUCTION_SIZES.with(|c| c.get())
}
#[cfg(not(test))]
pub(super) fn test_sizes() -> bool {
    false
}

/// When each chat's pack store root was last swept for unnamed tail chunks.
static PACK_SWEPT: std::sync::LazyLock<
    std::sync::Mutex<std::collections::HashMap<PathBuf, std::time::Instant>>,
> = std::sync::LazyLock::new(Default::default);

pub(super) fn pack_sweep_due(root: &Path, interval: std::time::Duration) -> bool {
    if interval.is_zero() {
        return true;
    }
    let swept = PACK_SWEPT.lock().unwrap_or_else(|e| e.into_inner());
    swept.get(root).is_none_or(|at| at.elapsed() >= interval)
}

pub(super) fn note_pack_swept(root: &Path) {
    PACK_SWEPT
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(root.to_path_buf(), std::time::Instant::now());
}

pub(super) fn forget_pack_swept(root: &Path) {
    PACK_SWEPT.lock().unwrap_or_else(|e| e.into_inner()).remove(root);
}
