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
