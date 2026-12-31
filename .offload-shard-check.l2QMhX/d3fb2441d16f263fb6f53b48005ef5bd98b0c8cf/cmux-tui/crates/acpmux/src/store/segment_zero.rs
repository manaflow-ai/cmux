//! [`LocalStore::history_writer`]'s segment `000000`: written whole beside `events/`, renamed in
//! under the writers' lock so a cold commit never removes a fresh one.

use super::*;

/// [`LocalStore::history_writer`]'s segment `000000`.
pub(super) struct SegmentZero<'a> {
    pub(super) store: &'a LocalStore,
    /// Taken by `commit`.
    pub(super) file: Option<std::io::BufWriter<File>>,
    pub(super) tmp: PathBuf,
    pub(super) path: PathBuf,
    pub(super) dir: PathBuf,
}

impl HistoryWriter for SegmentZero<'_> {
    fn write(&mut self, record: &EventRecord) -> Result<()> {
        let Some(file) = self.file.as_mut() else { anyhow::bail!("history segment committed") };
        serde_json::to_writer(&mut *file, record)?;
        file.write_all(b"\n")?;
        Ok(())
    }
    fn commit(mut self: Box<Self>) -> Result<()> {
        let Some(file) = self.file.take() else { anyhow::bail!("history segment committed") };
        let file = file.into_inner().map_err(|e| anyhow::anyhow!("{e}"))?;
        file.sync_all()?;
        {
            let _writers = self.store.writers.lock_or_recover();
            crate::home_fs::rename(&self.tmp, &self.path)?;
            cold_segments::supersede_history(&self.dir)?;
        }
        sync_directory(&self.dir)?;
        // `events/`, and the chat's folder, may be new (a fork with no record of its own yet): the
        // folders that name them are synced too, or a power loss could keep the meta that drops the
        // reference and lose the history it now stands for (review of #37020).
        for made in self.dir.ancestors().skip(1).take(2) {
            sync_directory(made)?;
        }
        Ok(())
    }
}

impl Drop for SegmentZero<'_> {
    /// One never committed leaves nothing; a committed one was renamed away.
    fn drop(&mut self) {
        let _ = crate::home_fs::remove_file(&self.tmp);
    }
}
