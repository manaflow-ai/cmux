//! Startup, catch-up, and error helpers extracted from `store/journal_store.rs`.

use super::*;

impl JournalStore {
    /// What the journal's open reported.
    #[cfg(test)]
    pub(in crate::store) fn opened(&self) -> &cmux_journal::OpenReport {
        &self.opened
    }

    /// Tests: the written-back segments listed for the next checkpoint (`Order::read_segments`):
    /// how many the open keeps open, and how many it closed.
    #[cfg(test)]
    pub(in crate::store) fn written_back(&self) -> (usize, usize) {
        let order = self.inner.order.lock_or_recover();
        let held = order
            .read_segments
            .values()
            .filter(|written| matches!(written, repair::WrittenBack::Held(_)))
            .count();
        (held, order.read_segments.len().saturating_sub(held))
    }

    pub(super) fn journal_error(error: AppendError) -> anyhow::Error {
        if error == AppendError::Closed {
            tracing::error!("the event journal is closed: no event is stored");
        }
        anyhow::anyhow!("the event journal: {error}")
    }
}

/// [`crate::store::open`] with the journal on `storage` (a simulated file system in the crash
/// tests) and its own limits.
#[cfg(test)]
pub(crate) fn open_with_journal(
    config: &StoreConfig,
    root: &Path,
    storage: Arc<dyn cmux_journal::Storage>,
    journal: cmux_journal::Config,
) -> Result<Box<dyn Store>> {
    Ok(Box::new(JournalStore::open(config, root, storage, journal)?))
}

/// Opens the journal, replaying the records after `from`; waits up to [`LOCK_WAIT`] while another
/// process holds it (the daemon before a restart, still exiting).
pub(super) fn open_journal(
    storage: Arc<dyn cmux_journal::Storage>,
    dir: &Path,
    config: cmux_journal::Config,
    from: Lsn,
) -> Result<(Journal, cmux_journal::OpenReport, Replay)> {
    let deadline = Instant::now().checked_add(LOCK_WAIT);
    loop {
        let mut replay = Replay::default();
        let opened =
            Journal::open(Arc::clone(&storage), dir, config.clone(), from, &mut |record| {
                replay.take(record)
            });
        match opened {
            Ok((journal, report)) => return Ok((journal, report, replay)),
            Err(OpenError::Locked)
                if deadline.is_some_and(|deadline| Instant::now() < deadline) =>
            {
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(error) => anyhow::bail!("open the event journal: {error}"),
        }
    }
}

/// A journal a run left behind is replayed into the logs, checkpointed and retired, so the home's
/// `sessions/` hold every acknowledged change on their own (`store::catch_up_journal`; DESIGN.md
/// 3.3c, the catch-up of 3.6). Nothing to do when there is no journal.
pub(in crate::store) fn catch_up(config: &StoreConfig, home: &Path) -> Result<()> {
    if crate::home_fs::symlink_metadata(home.join(JOURNAL_DIR)).is_err() {
        return Ok(());
    }
    let store = JournalStore::open(
        config,
        home,
        Arc::new(FencedStorage::daemon()),
        cmux_journal::Config::default(),
    )?;
    store.inner.checkpoint()?;
    Store::seal(&store);
    Ok(())
}

impl Inner {
    /// Keeps a chat's metadata image beside the logs:
    /// `<home>/journal-unapplied/<id>.<lsn>.session.json`, owner-only, written whole under a
    /// temporary name, synced, renamed into place, the folder synced (`Inner::write_kept`; an
    /// error at any step is returned, as for kept lines). A new file each time, so a restart that
    /// keeps the image aside again after a failed folder sync makes its entry again (review of
    /// #35963, finding 1): the folder's next sync covers that new entry.
    pub(super) fn keep_aside_meta(&self, id: &str, lsn: Lsn, image: &[u8]) -> Result<PathBuf> {
        self.write_kept(id, &format!("{lsn}.session.json"), None, &[image.to_vec()])
    }

    /// Keeps a replayed image aside: a whole one as [`Self::keep_aside_meta`] does, the changes
    /// of one that does not rebuild as `<id>.<lsn>.session-changes.ndjson`, one JSON body per
    /// line, oldest first.
    pub(super) fn keep_aside_image(
        &self,
        id: &str,
        lsn: Lsn,
        image: &meta::Image,
    ) -> Result<PathBuf> {
        match image {
            meta::Image::Whole(image) => self.keep_aside_meta(id, lsn, image),
            _ => self.write_kept(
                id,
                &format!("{lsn}.session-changes.ndjson"),
                None,
                &[image.aside()],
            ),
        }
    }
}

impl JournalStore {
    #[cfg(test)]
    pub(in crate::store) fn has_cached_image(&self, id: &str) -> bool {
        self.inner.order.lock_or_recover().images.contains_key(id)
    }
}

/// The image `dir`'s `session.json` holds when this journal (`journal`) wrote it: its LSN and the
/// image as compact JSON, without the journal's keys. `None` for any other file, or none.
pub(super) fn journaled_image(dir: &Path, journal: u64) -> Option<(Lsn, Vec<u8>)> {
    let path = dir.join("session.json");
    let mut bytes = Vec::new();
    std::io::Read::read_to_end(&mut crate::config::private_state_file(&path).ok()?, &mut bytes)
        .ok()?;
    let mut object: serde_json::Map<String, serde_json::Value> =
        serde_json::from_slice(&bytes).ok()?;
    let lsn = object.remove(meta::JOURNAL_LSN_KEY)?.as_u64().filter(|lsn| *lsn > 0)?;
    let id = object.remove(meta::JOURNAL_ID_KEY)?;
    (id.as_str() == Some(meta::journal_id_text(journal).as_str())).then_some(())?;
    Some((lsn, serde_json::to_vec(&object).ok()?))
}
