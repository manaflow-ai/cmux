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

/// Frames `id` and serializes `record` (including blob offloading and trailing newline) directly
/// into a single journal payload buffer, returning `(payload, line_offset)` so both the journal
/// append and the local segment write borrow the same bytes without an intermediate `String`.
pub(super) fn encode_log_record(
    local: &LocalStore,
    id: &str,
    record: &EventRecord,
) -> Result<(Vec<u8>, usize)> {
    let len = u32::try_from(id.len()).unwrap_or(u32::MAX);
    let line_off = 4usize.saturating_add(id.len());
    let mut payload = Vec::with_capacity(line_off.saturating_add(256));
    payload.extend_from_slice(&len.to_le_bytes());
    payload.extend_from_slice(id.as_bytes());
    local.encode_record_line_into(id, record, &mut payload)?;
    Ok((payload, line_off))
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

#[cfg(test)]
mod wave30_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn encode_log_record_matches_encode_record_line_and_encode_log() {
        let dir = tempfile::tempdir().unwrap();
        let local = LocalStore::new(dir.path().to_path_buf(), 64 * 1024 * 1024)
            .unwrap()
            .with_blob_offload_min_bytes(64);
        for (id, msg) in [
            ("chat-1", json!({"text": "short chunk"})),
            ("chat-offload", json!({"big": "z".repeat(256)})),
        ] {
            let rec = EventRecord {
                seq: 42,
                at: 1_700_000_000_000,
                dir: "in".into(),
                kind: "agent_message_chunk".into(),
                msg,
                host_seq: Some(7),
            };
            let old_line = local.encode_record_line(id, &rec).unwrap();
            let old_payload = encode_log(id, old_line.as_bytes());
            let (new_payload, line_off) = encode_log_record(&local, id, &rec).unwrap();
            assert_eq!(new_payload, old_payload);
            assert_eq!(new_payload.get(line_off..).unwrap(), old_line.as_bytes());
        }
    }

    #[test]
    #[ignore = "Wave 30 benchmark: single-buffer encode_log_record vs two-buffer encode_record_line + encode_log"]
    fn bench_wave30_encode_log_record() {
        let dir = tempfile::tempdir().unwrap();
        let local = LocalStore::new(dir.path().to_path_buf(), 64 * 1024 * 1024)
            .unwrap()
            .with_blob_offload_min_bytes(0);
        let id = "session-0123456789abcdef";
        let records: Vec<EventRecord> = (0..10_000_u64)
            .map(|i| EventRecord {
                seq: i,
                at: 1_700_000_000_000 + i,
                dir: "in".into(),
                kind: "agent_message_chunk".into(),
                msg: json!({
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": id,
                        "update": {
                            "sessionUpdate": "agent_message_chunk",
                            "messageId": "m-1",
                            "content": {"type": "text", "text": "The quick brown fox jumps over the lazy dog. "}
                        }
                    }
                }),
                host_seq: Some(i),
            })
            .collect();

        let iters = 5;
        let t0 = std::time::Instant::now();
        for _ in 0..iters {
            for r in &records {
                let line = local.encode_record_line(id, r).unwrap();
                let payload = encode_log(id, line.as_bytes());
                std::hint::black_box(payload);
            }
        }
        let legacy_ms = t0.elapsed().as_secs_f64() * 1000.0 / f64::from(iters);

        let t1 = std::time::Instant::now();
        for _ in 0..iters {
            for r in &records {
                let payload = encode_log_record(&local, id, r).unwrap();
                std::hint::black_box(payload);
            }
        }
        let new_ms = t1.elapsed().as_secs_f64() * 1000.0 / f64::from(iters);

        eprintln!(
            "WAVE30_BENCH encode_log_record (10k records): legacy={:.2}ms new={:.2}ms speedup={:.2}x",
            legacy_ms,
            new_ms,
            legacy_ms / new_ms,
        );
    }
}
