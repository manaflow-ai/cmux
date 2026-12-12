//! Record framing helpers and `Drop` for `JournalStore` (`store/journal_store.rs`).

use super::*;

pub(super) fn encode_log(id: &str, line: &[u8]) -> Vec<u8> {
    let len = u32::try_from(id.len()).unwrap_or(u32::MAX);
    let mut payload =
        Vec::with_capacity(4usize.saturating_add(id.len()).saturating_add(line.len()));
    payload.extend_from_slice(&len.to_le_bytes());
    payload.extend_from_slice(id.as_bytes());
    payload.extend_from_slice(line);
    payload
}

/// [`decode_log`], for the tests that read the journal itself.
#[cfg(test)]
pub(in super::super) fn decode_log_for_test(payload: &[u8]) -> Option<(String, &[u8])> {
    decode_log(payload)
}

pub(super) fn decode_log(payload: &[u8]) -> Option<(String, &[u8])> {
    let len = usize::try_from(u32::from_le_bytes(payload.get(..4)?.try_into().ok()?)).ok()?;
    let end = 4usize.checked_add(len)?;
    let id = std::str::from_utf8(payload.get(4..end)?).ok()?;
    Some((id.to_owned(), payload.get(end..)?))
}

/// The `seq` of a whole log line, or `None` when it does not read.
pub(super) fn line_seq(line: &[u8]) -> Option<u64> {
    record_seq(line).or_else(|| parse_record(line).ok().map(|record| record.seq))
}

impl Drop for JournalStore {
    /// Stops the checkpointer and the folder syncer. No checkpoint here: a drop is not a shutdown
    /// (`flush` is).
    fn drop(&mut self) {
        self.inner.ending.store(true, std::sync::atomic::Ordering::SeqCst);
        self.inner.timer.lock_or_recover().stop = true;
        self.inner.wake.notify_all();
        self.inner.new_folders.stop();
        if let Some(handle) = self.checkpointer.lock_or_recover().take() {
            let _ = handle.join();
        }
        if let Some(handle) = self.folder_syncer.lock_or_recover().take() {
            let _ = handle.join();
        }
    }
}
