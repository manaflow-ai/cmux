//! A moved chat's history, fetched just in time (capability `transfer-history-jit-v1`).
//!
//! Leo, 2026-11-29: "the compressed session history or whatever, like sometimes we may not even
//! need to do it. It's like, okay, we can load it on demand. It's like just-in-time type stuff."
//!
//! A history-later move (`transfer_history.rs`) leaves the chat's older history on the source and
//! carries it after the commit. With `ACPMUX_MOVE_HISTORY_JIT=1` the client carries nothing after
//! the commit either: it tells the target where the source's daemon is
//! (`_acpmux/transfer_history_jit {sessionId, throughSeq, source: {socket}}`), and the target
//! fetches the history from it the first time a read reaches before the tail
//! ([`Hub::history_jit_before_read`]). The fetch is the same channel a history-later move uses:
//! `transfer_history_have` here, `transfer_history_export` and `transfer_read` there, then
//! `transfer_stage`, `transfer_write`, `transfer_stage_finish` and `transfer_history` here.
//! A chat nobody scrolls back in never copies its history.
//!
//! A fetch that fails leaves the chat as a history-later move whose history has not arrived:
//! the tail reads, the note stays, and the next read past [`RETRY_AFTER`] tries again.

use super::*;
use crate::hub::transfer_watch::own_socket;

/// Beside `transfer-history-pending.json`: where the history waits (`{socket, throughSeq}`).
const JIT_FILE: &str = "transfer-history-jit.json";

/// How long a failed fetch keeps reads from asking the source again.
const RETRY_AFTER: std::time::Duration = std::time::Duration::from_secs(30);

/// The longest one step of a fetch waits on the source (a page, the export).
const STEP_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(120);

/// One fetch per chat at a time; a read that comes while one runs waits for it.
static FETCHES: std::sync::LazyLock<
    std::sync::Mutex<std::collections::HashMap<String, Arc<tokio::sync::Mutex<()>>>>,
> = std::sync::LazyLock::new(Default::default);

/// When a chat's last fetch failed.
static FAILED: std::sync::LazyLock<
    std::sync::Mutex<std::collections::HashMap<String, std::time::Instant>>,
> = std::sync::LazyLock::new(Default::default);

/// Whether a read of a chat whose history starts after `after_seq` reaches before it: a
/// forward read from below it, a backward page from its first record or before, or the prompt
/// index (which walks the whole log). A newest page asked without `beforeSeq` reads forward
/// from `afterSeq` (0 when unset).
pub(crate) fn read_reaches_history(params: &Value, after_seq: u64) -> bool {
    let num = |k: &str| params.get(k).and_then(Value::as_u64);
    if params.get("promptIndex").and_then(Value::as_bool) == Some(true) {
        return true;
    }
    if params.get("sinceSeen").and_then(Value::as_bool) == Some(true) {
        return false;
    }
    match num("beforeSeq") {
        Some(before) => before <= after_seq.saturating_add(1),
        None => num("afterSeq").unwrap_or(0) < after_seq,
    }
}

impl Hub {
    fn jit_note(&self, id: &str) -> Option<PathBuf> {
        Some(self.store.session_path(id)?.join(JIT_FILE))
    }

    /// `_acpmux/transfer_history_jit {sessionId, throughSeq, source: {socket}}`: the chat's
    /// history stays on the daemon at `socket` until a read here first reaches it.
    pub(in crate::hub) fn transfer_history_jit(
        &self,
        session: &Arc<Session>,
        params: &Value,
    ) -> Result<Value, RpcError> {
        let Some((after, _)) = self.history_awaited(&session.id) else {
            return Err(transfer_error("history", "this chat awaits no history"));
        };
        if params.get("throughSeq").and_then(Value::as_u64) != Some(after) {
            return Err(transfer_error(
                "diverged",
                format!("this chat awaits its history through seq {after}"),
            ));
        }
        let socket = field(field(params, "source"), "socket").as_str().unwrap_or("");
        if !own_socket(Path::new(socket)) {
            return Err(RpcError::invalid_params(
                "transfer: history_jit needs the source's socket, one this user owns",
            ));
        }
        let Some(note) = self.store.session_dir(&session.id).map(|d| d.join(JIT_FILE)) else {
            return Err(transfer_error("history", "this store takes no history after a move"));
        };
        let noted = json!({"socket": socket, "throughSeq": after, "at": crate::store::now_ms()});
        crate::home_fs::write(&note, noted.to_string())
            .map_err(|e| RpcError::internal(format!("transfer: {e:#}")))?;
        Ok(json!({"sessionId": session.id, "throughSeq": after, "jit": true}))
    }

    /// Before `_acpmux/events` reads chat `params.sessionId`: when its history waits on the
    /// source ([`Hub::transfer_history_jit`]) and the read reaches it, fetch it first. Costs one
    /// small file read for a chat whose history waits, and none for any other (no note).
    pub(crate) async fn history_jit_before_read(
        self: &Arc<Self>,
        session: &Arc<Session>,
        params: &Value,
    ) {
        let Some(path) = self.jit_note(&session.id) else { return };
        let Some(note) = read_json(&path) else { return };
        let Some(through) = field(&note, "throughSeq").as_u64() else { return };
        if !read_reaches_history(params, through) {
            return;
        }
        let failed_at = FAILED.lock().ok().and_then(|f| f.get(&session.id).copied());
        if failed_at.is_some_and(|at| at.elapsed() < RETRY_AFTER) {
            return;
        }
        let gate = {
            let Ok(mut fetches) = FETCHES.lock() else { return };
            fetches.entry(session.id.clone()).or_default().clone()
        };
        let _one = gate.lock().await;
        // Another read fetched it while this one waited.
        if !path.exists() {
            return;
        }
        let socket = PathBuf::from(field(&note, "socket").as_str().unwrap_or(""));
        let started = std::time::Instant::now();
        match self.fetch_history(session, &socket, through).await {
            Ok((records, bytes)) => {
                let _ = crate::home_fs::remove_file(&path);
                if let Ok(mut failed) = FAILED.lock() {
                    failed.remove(&session.id);
                }
                tracing::info!(
                    session = %session.id, records, bytes, through,
                    ms = started.elapsed().as_millis() as u64,
                    "history fetched on first read"
                );
            }
            Err(error) => {
                if let Ok(mut failed) = FAILED.lock() {
                    failed.insert(session.id.clone(), std::time::Instant::now());
                }
                tracing::warn!(session = %session.id, "history not fetched: {error:#}");
            }
        }
    }

    /// The history-later follow (`cli/run/transfer.rs` `history_follows`), run by the target
    /// against the source's socket. Answers `(records, bytes sent)`.
    async fn fetch_history(
        self: &Arc<Self>,
        session: &Arc<Session>,
        socket: &Path,
        through: u64,
    ) -> anyhow::Result<(u64, u64)> {
        let id = session.id.as_str();
        let rpc = |e: RpcError| anyhow::anyhow!("{}", e.message);
        let step = |what: &'static str| move |_| anyhow::anyhow!("{what}: no answer in time");
        let source = tokio::time::timeout(STEP_TIMEOUT, crate::client::Client::connect(socket))
            .await
            .map_err(step("connect"))??;
        let hello = json!({"protocolVersion": 1, "clientInfo": {"name": "acpmux-history-jit"}});
        source.request(crate::rpc::method::INITIALIZE, hello).await?;
        let have = self.transfer_history_have(&json!({"sessionId": id})).map_err(rpc)?;
        let ask = json!({"sessionId": id, "throughSeq": through, "have": field(&have, "have")});
        let export = source.request("_acpmux/transfer_history_export", ask);
        let export = tokio::time::timeout(STEP_TIMEOUT, export).await.map_err(step("export"))??;
        let stage = self.transfer_stage(&json!({"manifest": export})).map_err(rpc)?;
        let stage_id = field(&stage, "stageId").clone();
        let mut sent = 0u64;
        for file in field(&export, "files").as_array().into_iter().flatten() {
            let (path, mut offset) = (field(file, "path"), 0u64);
            loop {
                let read = json!({"transferId": field(&export, "prepareId"), "path": path,
                                  "offset": offset, "limit": super::super::MAX_PAGE});
                let page = source.request("_acpmux/transfer_read", read);
                let page =
                    tokio::time::timeout(STEP_TIMEOUT, page).await.map_err(step("read"))??;
                let next = field(&page, "next")
                    .as_u64()
                    .ok_or_else(|| anyhow::anyhow!("transfer_read: no next"))?;
                let write = json!({"receiveId": stage_id, "path": path, "offset": offset,
                                   "data": field(&page, "data")});
                self.transfer_write(&write).map_err(rpc)?;
                sent = sent.saturating_add(next.saturating_sub(offset));
                offset = next;
                if *field(&page, "eof") == true {
                    break;
                }
            }
        }
        let finish = json!({"stageId": stage_id});
        crate::qos::off_worker(|| self.transfer_stage_finish(&finish)).map_err(rpc)?;
        let take = json!({"sessionId": id, "stageId": stage_id});
        let arrived =
            crate::qos::off_worker(|| self.transfer_history(session, &take)).map_err(rpc)?;
        Ok((field(&arrived, "records").as_u64().unwrap_or(0), sent))
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::read_reaches_history;
    use serde_json::json;

    #[test]
    fn only_reads_below_the_tail_fetch() {
        // The tail holds seqs 101.. : its newest page and forward reads within it fetch nothing.
        assert!(!read_reaches_history(&json!({"beforeSeq": 500, "limit": 50}), 100));
        assert!(!read_reaches_history(&json!({"afterSeq": 100}), 100));
        assert!(!read_reaches_history(&json!({"afterSeq": 300}), 100));
        assert!(!read_reaches_history(&json!({"sinceSeen": true}), 100));
        // Scrolling up past the tail's first record, a forward read from below it, a whole-log
        // read, and the prompt index all reach the history.
        assert!(read_reaches_history(&json!({"beforeSeq": 101}), 100));
        assert!(read_reaches_history(&json!({"beforeSeq": 40}), 100));
        assert!(read_reaches_history(&json!({"afterSeq": 10}), 100));
        assert!(read_reaches_history(&json!({}), 100));
        assert!(read_reaches_history(&json!({"promptIndex": true, "beforeSeq": 900}), 100));
    }
}
