//! The last few `_acpmux/events` replies, kept while their chat's log is unchanged
//! (cmuxterm-hq#13733, CMUX-672: idle CPU, RAM and disk "as low to 0 as possible").
//!
//! The app asks for a chat's newest page (400 records, 128 KiB) again and again while nothing is
//! appended: three identical asks within 200 ms on one chat, and the same page of a chat every few
//! seconds. Each ask read the log's tail back until the page filled: on a chat whose last records
//! are mostly kinds the page skips, megabytes of log for a 128 KiB reply. A daemon with an app
//! attached read 159 MB in 30 s for 45 pages (15.8 GB an hour, every byte from the page cache;
//! 6.8 to 15.7 GB an hour on a Mac with 6 chats open, cmuxterm-hq#13733).
//!
//! A reply is kept with the chat's `lastSeq` and log stamp (`store/log_bytes.rs`: a compaction, a
//! cut or a fork's history bumps it) it was read under, and answers the same ask while both are
//! the same: no record was appended and no line read differently. An append makes the next ask
//! read the log as before. Kept only:
//! - for a caller-independent ask: a `sinceSeen` page follows its reader's own cursor;
//! - for a page of at most [`MAX_PAGE_BYTES`];
//! - for a page with no ask in it: an ask reads as acpmux shows it now (`Hub::display_logged`),
//!   which a decision on another chat's policy can change with no record in this log.
//!
//! At most [`ENTRIES`] replies, the least recently asked dropped first: [`ENTRIES`] times
//! [`MAX_PAGE_BYTES`] bounds the memory, whatever the number of chats.

use std::collections::VecDeque;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::{Arc, Mutex};

use serde_json::Value;

use crate::store::EventRecord;

/// How many replies are kept: recent open/older/prompt-index pages across active chats.
pub(crate) const ENTRIES: usize = 32;

/// The largest single page kept (covers 1–2 MiB older scroll pages and full prompt skeletons).
pub(crate) const MAX_PAGE_BYTES: usize = 2 << 20;

/// Total serialized-byte budget across all kept replies so raising `MAX_PAGE_BYTES` keeps memory bounded.
pub(crate) const MAX_TOTAL_BYTES: usize = 16 << 20;

/// The most event RPC reads that may enter blocking work at once. The same ask waits
/// in the same slot and can use the first read's reply while the log is still unchanged.
const READ_SLOTS: usize = 8;

struct Entry {
    session: String,
    key: String,
    last_seq: u64,
    stamp: u64,
    /// True when the cached reply was read strictly before a sealed seq bound (`beforeSeq <= last_seq`
    /// or `cursor <= last_seq`), so new appends at the tail cannot alter its records as long as
    /// `stamp` is unchanged.
    sealed: bool,
    bytes: usize,
    reply: Arc<Value>,
}

fn value_approx_bytes(v: &Value) -> usize {
    match v {
        Value::Null | Value::Bool(_) => 8,
        Value::Number(_) => 16,
        Value::String(s) => s.len() + 24,
        Value::Array(items) => 24 + items.iter().map(value_approx_bytes).sum::<usize>(),
        Value::Object(map) => {
            24 + map.iter().map(|(k, v)| k.len() + 24 + value_approx_bytes(v)).sum::<usize>()
        }
    }
}

/// The kept replies, newest asked first.
#[derive(Default)]
pub(crate) struct PageReplies {
    entries: Mutex<VecDeque<Entry>>,
    reads: [tokio::sync::Mutex<()>; READ_SLOTS],
    /// Where each subagent's records start in its chat's log, once a read proved it
    /// (`subagent_starts.rs`): its later pages read from there.
    pub(crate) starts: super::paging::subagent_starts::SubagentStarts,
    /// Per-session cache of image ids named by prompts (`prompt_images.rs`), invalidated on
    /// `log_stamp` change so repeated `_acpmux/attachment` lookups avoid rescanning the log.
    pub(crate) prompt_images: super::prompt_images::PromptImageNames,
}

/// The ask's key: its params as sent, less `_meta` (who sent it, not what it asks).
pub(crate) fn key(params: &Value) -> String {
    match params {
        Value::Object(fields) => {
            let mut fields = fields.clone();
            fields.remove("_meta");
            Value::Object(fields).to_string()
        }
        other => other.to_string(),
    }
}

/// Whether a page may be kept: none of its records reads as live state (module docs).
pub(crate) fn keepable(records: &[EventRecord]) -> bool {
    !records.iter().any(|rec| {
        rec.kind.starts_with("permission")
            || rec.msg.get("method").and_then(Value::as_str)
                == Some(crate::rpc::method::SESSION_REQUEST_PERMISSION)
    })
}

impl PageReplies {
    pub(crate) async fn read_slot(&self, key: &str) -> Option<tokio::sync::MutexGuard<'_, ()>> {
        let mut hash = DefaultHasher::new();
        key.hash(&mut hash);
        let slot = (hash.finish() % READ_SLOTS as u64) as usize;
        Some(self.reads.get(slot)?.lock().await)
    }

    /// The reply kept for this ask of chat `session`, when its log is still at `stamp` and either
    /// at the same `last_seq` or (for sealed historical pages) at any newer `last_seq >= entry.last_seq`.
    pub(crate) fn get(&self, session: &str, key: &str, last_seq: u64, stamp: u64) -> Option<Value> {
        let (reply, refresh_last) = {
            let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
            let at = entries.iter().position(|e| e.session == session && e.key == key)?;
            let entry = entries.remove(at)?;
            let valid = entry.stamp == stamp
                && (entry.last_seq == last_seq || (entry.sealed && last_seq >= entry.last_seq));
            if !valid {
                return None;
            }
            let refresh_last = entry.last_seq != last_seq;
            let reply = Arc::clone(&entry.reply);
            entries.push_front(entry);
            (reply, refresh_last)
        };
        let mut reply = (*reply).clone();
        if refresh_last
            && let Some(obj) = reply.as_object_mut()
            && obj.contains_key("lastSeq")
        {
            obj.insert("lastSeq".into(), Value::from(last_seq));
        }
        Some(reply)
    }

    /// Keeps `reply` for this ask, read under `last_seq` and `stamp` (invalidates on any tail growth).
    pub(crate) fn put(&self, session: &str, key: String, last_seq: u64, stamp: u64, reply: Value) {
        self.put_with_sealed(session, key, last_seq, stamp, false, reply);
    }

    /// Keeps `reply` for a sealed historical page whose exclusive seq bound was `<= last_seq`
    /// when read: tail appends do not invalidate it while `stamp` stays unchanged.
    pub(crate) fn put_sealed(
        &self,
        session: &str,
        key: String,
        last_seq: u64,
        stamp: u64,
        reply: Value,
    ) {
        self.put_with_sealed(session, key, last_seq, stamp, true, reply);
    }

    fn put_with_sealed(
        &self,
        session: &str,
        key: String,
        last_seq: u64,
        stamp: u64,
        sealed: bool,
        reply: Value,
    ) {
        let bytes = value_approx_bytes(&reply).saturating_add(key.len());
        if bytes > MAX_TOTAL_BYTES / 2 {
            return;
        }
        let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        entries.retain(|e| !(e.session == session && e.key == key));
        entries.push_front(Entry {
            session: session.to_owned(),
            key,
            last_seq,
            stamp,
            sealed,
            bytes,
            reply: Arc::new(reply),
        });
        entries.truncate(ENTRIES);
        let mut total: usize = entries.iter().map(|e| e.bytes).sum();
        while entries.len() > 1 && total > MAX_TOTAL_BYTES {
            if let Some(dropped) = entries.pop_back() {
                total = total.saturating_sub(dropped.bytes);
            } else {
                break;
            }
        }
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.entries.lock().unwrap_or_else(|e| e.into_inner()).len()
    }
}

impl super::Hub {
    /// Chat `id`'s log stamp, which a kept reply was read under: None when it does not read.
    pub(crate) fn page_log_stamp(&self, id: &str) -> Option<u64> {
        self.store.log_stamp(id).ok()
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "page_replies_tests.rs"]
mod tests;

/// Which rows a list read holds: this daemon's always, the ssh peers' when `peers`, the hub
/// machines' (`mesh_book.rs`) when `hub`. A connection that cannot open a hub machine's chat (a
/// web client with the listener token and no enrolled device, `server/mesh_read.rs`
/// `may_reach_hub`) is never listed one: each was a row whose every open was refused
/// `device.required` (cmux#54008 drew that refusal; Leo, 2026-11-30: "i feel like 54008 shouldnt
/// land we should just prevent the problem from being fixed at the root").
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Reach {
    pub(crate) peers: bool,
    pub(crate) hub: bool,
}

impl Reach {
    /// Every row: this daemon's, the peers' and the hub machines'.
    pub(crate) const ALL: Self = Self { peers: true, hub: true };
    /// This daemon's rows alone (a peer daemon's link).
    pub(crate) const OWN: Self = Self { peers: false, hub: false };
    /// Every row but the hub machines'.
    pub(crate) const NO_HUB: Self = Self { peers: true, hub: false };

    /// [`Self::OWN`] when `own_only`, else [`Self::ALL`].
    #[cfg(test)]
    pub(crate) const fn own_only(own_only: bool) -> Self {
        if own_only { Self::OWN } else { Self::ALL }
    }

    /// Whether it holds this daemon's rows alone.
    pub(crate) const fn is_own(self) -> bool {
        !self.peers && !self.hub
    }
}
