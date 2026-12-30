//! The store that keeps sessions and their events in memory (`store.mode` `memory`; tests).

use super::*;

#[cfg(any(test, feature = "test-support"))]
thread_local! {
    /// Tests: every append on this thread is refused, as a journal whose backlog is full refuses.
    pub static REFUSE_APPENDS: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    /// Tests: this store reads as one that cannot write a fork's history, so a fork copies the
    /// chat's records (`hub/fork.rs`) instead of referencing them.
    pub static COPY_FORKS: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

#[derive(Default)]
pub struct MemoryStore {
    inner: Mutex<HashMap<String, (SessionMeta, Vec<EventRecord>)>>,
    /// Each chat's held tool output bodies, by slot (`Store::keep_held`).
    held: Mutex<HashMap<String, BTreeMap<String, Vec<u8>>>>,
}

impl StoreOps for MemoryStore {
    fn writes_history(&self) -> bool {
        #[cfg(any(test, feature = "test-support"))]
        if COPY_FORKS.with(std::cell::Cell::get) {
            return false;
        }
        true
    }
    fn history_writer(&self, id: &str) -> Result<Option<Box<dyn HistoryWriter + '_>>> {
        Ok(Some(Box::new(MemoryHistory { store: self, id: id.to_owned(), records: Vec::new() })))
    }
}

impl Store for MemoryStore {
    fn list(&self) -> Result<Vec<SessionMeta>> {
        Ok(self.inner.lock_or_recover().values().map(|(m, _)| m.clone()).collect())
    }
    fn load(&self, id: &str) -> Result<Option<SessionMeta>> {
        Ok(self.inner.lock_or_recover().get(id).map(|(m, _)| m.clone()))
    }
    fn save(&self, meta: &SessionMeta) -> Result<()> {
        let mut g = self.inner.lock_or_recover();
        g.entry(meta.id.clone())
            .and_modify(|(m, _)| *m = meta.clone())
            .or_insert_with(|| (meta.clone(), Vec::new()));
        Ok(())
    }
    fn append(&self, id: &str, record: &EventRecord) -> Result<()> {
        #[cfg(any(test, feature = "test-support"))]
        if REFUSE_APPENDS.with(std::cell::Cell::get) {
            anyhow::bail!("refused (test)");
        }
        let mut g = self.inner.lock_or_recover();
        if let Some((_, events)) = g.get_mut(id) {
            events.push(record.clone());
            // Bound memory: keep the newest 20k events.
            if events.len() > 20_000 {
                let drop = events.len().saturating_sub(20_000);
                events.drain(..drop);
            }
        }
        Ok(())
    }
    fn truncate_after(&self, id: &str, after: u64) -> Result<bool> {
        let mut g = self.inner.lock_or_recover();
        if let Some((_, events)) = g.get_mut(id) {
            events.retain(|e| e.seq <= after);
        }
        Ok(true)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> Result<Vec<EventRecord>> {
        let g = self.inner.lock_or_recover();
        Ok(g.get(id)
            .map(|(_, ev)| ev.iter().filter(|e| e.seq > after).take(limit).cloned().collect())
            .unwrap_or_default())
    }
    /// Newest first, a bounded window at a time: a visitor that stops early clones only the
    /// windows it read, and it runs off the lock.
    fn scan_back(
        &self,
        id: &str,
        after: u64,
        before: u64,
        skip: &dyn Fn(&[u8], &[u8]) -> bool,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> Result<()> {
        const WINDOW: usize = 256;
        let mut before = before;
        loop {
            let (window, lowest) = {
                let g = self.inner.lock_or_recover();
                let Some((_, events)) = g.get(id) else { return Ok(()) };
                let end = events.partition_point(|e| e.seq < before);
                let mut window = Vec::new();
                let mut lowest = None;
                for e in events
                    .get(..end)
                    .unwrap_or_default()
                    .iter()
                    .rev()
                    .take_while(|e| e.seq > after)
                    .take(WINDOW)
                {
                    lowest = Some(e.seq);
                    if !skip(e.dir.as_bytes(), e.kind.as_bytes()) {
                        window.push(e.clone());
                    }
                }
                (window, lowest)
            };
            let Some(lowest) = lowest else { return Ok(()) };
            for record in window {
                if !visit(record) {
                    return Ok(());
                }
            }
            before = lowest;
        }
    }
    /// Kept while the store is: a hub opened again on the same store (a restart, in a test) reads
    /// them. Never for a chat the store does not hold, as a deleted chat's folder is not made again.
    fn keep_held(&self, id: &str, slot: &str, held: Option<&[u8]>) -> Result<()> {
        anyhow::ensure!(super::deferred::is_slot(slot), "{slot:?} names no held slot");
        match held {
            Some(bytes) => {
                anyhow::ensure!(self.inner.lock_or_recover().contains_key(id), "no chat {id}");
                let mut held = self.held.lock_or_recover();
                held.entry(id.to_owned()).or_default().insert(slot.to_owned(), bytes.to_vec());
            }
            None => {
                if let Some(slots) = self.held.lock_or_recover().get_mut(id) {
                    slots.remove(slot);
                }
            }
        }
        Ok(())
    }
    fn kept_held(&self, id: &str) -> Result<Vec<(String, Vec<u8>)>> {
        let held = self.held.lock_or_recover();
        Ok(held.get(id).map(|slots| slots.clone().into_iter().collect()).unwrap_or_default())
    }
    fn delete(&self, id: &str) -> Result<()> {
        self.inner.lock_or_recover().remove(id);
        self.held.lock_or_recover().remove(id);
        Ok(())
    }
}

/// [`MemoryStore::history_writer`]: the records go in front of the log at `commit`.
struct MemoryHistory<'a> {
    store: &'a MemoryStore,
    id: String,
    records: Vec<EventRecord>,
}

impl HistoryWriter for MemoryHistory<'_> {
    fn write(&mut self, record: &EventRecord) -> Result<()> {
        self.records.push(record.clone());
        Ok(())
    }
    fn commit(self: Box<Self>) -> Result<()> {
        let mut g = self.store.inner.lock_or_recover();
        if let Some((_, events)) = g.get_mut(&self.id) {
            let mut records = self.records;
            records.append(events);
            *events = records;
        }
        Ok(())
    }
}
