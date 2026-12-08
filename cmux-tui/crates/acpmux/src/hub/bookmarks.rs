//! Part of `Hub`; see `hub/mod.rs`. Prompt bookmarks (`_acpmux/bookmark_get`,
//! `_acpmux/bookmark_set`): the person's marks on a chat's own prompts, from
//! the pane's thread minimap, and the Pin of a message's action row. Each is
//! the seq of a `user_message` record (a prompt) or a `turn_result` record (the
//! answer of its turn) in the chat's log, kept in its `SessionMeta` so a restart, a move and every
//! attached pane see the same marks. A change is logged as a mux `bookmarks`
//! record, as tags are, which is how attached panes hear of it.

use super::*;
use std::collections::BTreeSet;

/// Bookmarks belonging to the prefix up to `fork_seq` (all negative native-history seqs plus
/// logged seqs `<= fork_seq`).
pub(super) fn bookmarks_through(bookmarks: &BTreeSet<i64>, fork_seq: u64) -> BTreeSet<i64> {
    bookmarks.range(..=i64::try_from(fork_seq).unwrap_or(i64::MAX)).copied().collect()
}

impl Hub {
    /// The most bookmarks one chat keeps.
    /// Measured: every change writes the whole list, in its `bookmarks` record and the meta
    /// save, up to 21 bytes a mark: 21 KB per change at 1,000.
    pub const MAX_BOOKMARKS: usize = 1000;

    /// Mark or unmark the prompt (or the turn's answer) logged at `seq`, and
    /// return the chat's marks. Only a `user_message` or `turn_result` record of
    /// this chat can be marked; unmarking takes any seq, so a mark whose message
    /// is gone can still be cleared.
    pub async fn set_bookmark(
        self: &Arc<Self>,
        session: &Session,
        seq: i64,
        bookmarked: bool,
    ) -> Result<Vec<i64>, RpcError> {
        if bookmarked && !self.is_markable(session, seq).await {
            return Err(RpcError::invalid_params(format!(
                "seq {seq} is not a prompt or an answer in session {}",
                session.id
            )));
        }
        // One section under the chat's move lock for the check, the change, its record and its
        // save: two sets log (and save) in the order they change the marks, so the last record
        // every pane hears is the marks kept; and a move begins before the change or after it.
        let moving = session.moving.lock().unwrap_or_else(|e| e.into_inner());
        if moving.is_some() {
            return Err(queue::moving_error(session));
        }
        let (marks, before) = {
            let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            if bookmarked
                && !meta.bookmarks.contains(&seq)
                && meta.bookmarks.len() >= Self::MAX_BOOKMARKS
            {
                return Err(RpcError::invalid_params(format!(
                    "a chat keeps at most {} bookmarks",
                    Self::MAX_BOOKMARKS
                )));
            }
            let changed =
                if bookmarked { meta.bookmarks.insert(seq) } else { meta.bookmarks.remove(&seq) };
            let marks = meta.bookmarks.iter().copied().collect::<Vec<_>>();
            (marks, changed.then_some(meta.updated_at))
        };
        // Unchanged: answered once the earlier change that made the marks so is on disk.
        let Some(before) = before else {
            let durable = self.meta_barrier(session);
            drop(moving);
            return durable.map(|()| marks);
        };
        let record = self.append(session, "mux", "bookmarks", json!({"bookmarks": marks}));
        {
            // A mark is not chat activity: the session keeps its place in the list.
            let mut meta = session.meta.lock().unwrap_or_else(|e| e.into_inner());
            if meta.updated_at == record.at {
                meta.updated_at = before;
            }
        }
        // The rewind has no record of its own: told before the next list read, and the row placed
        // again in the list's order (`list_order.rs`).
        self.events.row_changed(session);
        // `append` notes the record before the timestamp rewind above. Note again after the
        // direct metadata write so a closed snapshot that raced the append cannot publish the
        // forward timestamp as this chat's newest continuation.
        self.chat_activity_cache.note(
            &session.id,
            "bookmarks",
            session.status() == crate::store::SessionStatus::Closed,
        );
        let saved = self.save_meta_answered(session);
        drop(moving);
        saved.map(|()| marks)
    }

    /// Whether `seq` is a prompt (`user_message`) or a turn's answer (`turn_result`) in the chat's
    /// log, or a deterministic negative native-transcript prompt seq (`native_history_chain::seq`)
    /// on a chat backed by a native transcript.
    async fn is_markable(self: &Arc<Self>, session: &Session, seq: i64) -> bool {
        if seq == 0 {
            return false;
        }
        if seq < 0 {
            return crate::hub::prompt_index_service::has_native_sources(self, session).await;
        }
        let seq = seq as u64;
        if seq > session.seq.load(Ordering::SeqCst) {
            return false;
        }
        let (hub, id) = (self.clone(), session.id.clone());
        let scan = tokio::task::spawn_blocking(move || {
            let mut found = false;
            let _ = hub.store.scan(&id, seq - 1, &mut |e: EventRecord| {
                found = e.seq == seq
                    && e.dir == "mux"
                    && (e.kind == "user_message" || e.kind == "turn_result");
                false
            });
            found
        });
        scan.await.unwrap_or(false)
    }
}

/// `marks` cut to the newest `Hub::MAX_BOOKMARKS`: a bundle from elsewhere may hold any number.
pub(super) fn capped(marks: &mut BTreeSet<i64>) {
    while marks.len() > Hub::MAX_BOOKMARKS {
        marks.pop_first();
    }
}
