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

/// Pre-serialized `_acpmux/events` reply held in [`PageReplies`], paired with compact
/// `(turn_id, max_agent_message_chunk_seq)` spans for lane-report read tracking.
#[derive(Clone)]
pub(crate) struct CachedPage {
    pub(crate) json: Arc<String>,
    pub(crate) lane_turns: Arc<[(String, u64)]>,
}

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
    page: CachedPage,
}

/// Replaces a leading `{"lastSeq":<digits>` prefix in O(1) without parsing or re-serializing JSON.
fn replace_leading_last_seq(json: &str, last_seq: u64) -> Option<String> {
    let rest = json.strip_prefix("{\"lastSeq\":")?;
    let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
    if digits == 0 {
        return None;
    }
    let tail = rest.get(digits..)?;
    if !tail.starts_with(',') && !tail.starts_with('}') {
        return None;
    }
    use std::fmt::Write as _;
    let mut out = String::with_capacity(11 + 20 + tail.len());
    let _ = write!(out, "{{\"lastSeq\":{last_seq}");
    out.push_str(tail);
    Some(out)
}

/// Refreshes `"lastSeq"` in a cached JSON string, using O(1) prefix splicing when serialized with
/// `"lastSeq"` first and falling back to `serde_json::Value` only for arbitrary test values.
fn refresh_json_last_seq(json: &str, last_seq: u64) -> Arc<String> {
    if let Some(spliced) = replace_leading_last_seq(json, last_seq) {
        return Arc::new(spliced);
    }
    if let Ok(mut value) = serde_json::from_str::<Value>(json) {
        if let Some(obj) = value.as_object_mut()
            && obj.contains_key("lastSeq")
        {
            obj.insert("lastSeq".into(), Value::from(last_seq));
        }
        return Arc::new(value.to_string());
    }
    Arc::new(json.to_owned())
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
        Value::Object(fields) if fields.contains_key("_meta") => {
            let mut fields = fields.clone();
            fields.remove("_meta");
            Value::Object(fields).to_string()
        }
        other => other.to_string(),
    }
}

/// Whether a page may be kept: none of its records reads as live state (module docs).
/// `permission_decision`, `permission_chat_allowance`, and non-spoken `permission_auto` records
/// do not depend on live orchestrator tags, so full-access chats stay cacheable.
pub(crate) fn keepable(records: &[EventRecord]) -> bool {
    !records.iter().any(|rec| {
        matches!(
            rec.kind.as_str(),
            "permission_request" | "permission_reissued" | "permission_group"
        ) || (rec.kind == "permission_auto"
            && rec
                .msg
                .get("request")
                .is_some_and(super::permissions::display::request_has_spoken_display))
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

    /// The pre-serialized reply kept for this ask of chat `session`, with zero `Value` cloning or
    /// re-serialization on hit (and O(1) `lastSeq` prefix splice for sealed historical pages).
    pub(crate) fn get_serialized(
        &self,
        session: &str,
        key: &str,
        last_seq: u64,
        stamp: u64,
    ) -> Option<CachedPage> {
        let (page, refresh_last) = {
            let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
            let at = entries.iter().position(|e| e.session == session && e.key == key)?;
            let entry = entries.remove(at)?;
            let valid = entry.stamp == stamp
                && (entry.last_seq == last_seq || (entry.sealed && last_seq >= entry.last_seq));
            if !valid {
                return None;
            }
            let refresh_last = entry.last_seq != last_seq;
            let page = entry.page.clone();
            entries.push_front(entry);
            (page, refresh_last)
        };
        if refresh_last {
            Some(CachedPage {
                json: refresh_json_last_seq(&page.json, last_seq),
                lane_turns: page.lane_turns,
            })
        } else {
            Some(page)
        }
    }

    /// Keeps a pre-serialized reply for this ask, with O(1) exact serialized-byte accounting.
    pub(crate) fn put_serialized(
        &self,
        session: &str,
        key: String,
        last_seq: u64,
        stamp: u64,
        sealed: bool,
        page: CachedPage,
    ) {
        let bytes = page.json.len().saturating_add(key.len());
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
            page,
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

    /// Value-level helper used by unit tests.
    #[cfg(test)]
    pub(crate) fn get(&self, session: &str, key: &str, last_seq: u64, stamp: u64) -> Option<Value> {
        let cached = self.get_serialized(session, key, last_seq, stamp)?;
        serde_json::from_str(&cached.json).ok()
    }

    /// Value-level helper used by unit tests.
    #[cfg(test)]
    pub(crate) fn put(&self, session: &str, key: String, last_seq: u64, stamp: u64, reply: Value) {
        self.put_serialized(
            session,
            key,
            last_seq,
            stamp,
            false,
            CachedPage { json: Arc::new(reply.to_string()), lane_turns: Arc::from([]) },
        );
    }

    /// Value-level helper used by unit tests.
    #[cfg(test)]
    pub(crate) fn put_sealed(
        &self,
        session: &str,
        key: String,
        last_seq: u64,
        stamp: u64,
        reply: Value,
    ) {
        self.put_serialized(
            session,
            key,
            last_seq,
            stamp,
            true,
            CachedPage { json: Arc::new(reply.to_string()), lane_turns: Arc::from([]) },
        );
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
