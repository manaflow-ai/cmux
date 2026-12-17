//! A copy of the older pages of chats only the mesh hub reaches, so a page read once is not read
//! through the hub again. Leo, 2026-12-01: "but why would you re-read unchanged data and why would
//! you not read it from a mirror". Before this every `_acpmux/events` page of such a chat crossed
//! the hub each time it was asked (a round trip through the far machine's inbox each, in 64 KiB
//! parts), and only reads running at the same moment were joined (`mesh_read_flights`): the pane
//! scrolling back over a long chat, then down and up again, read the same pages again.
//!
//! What is kept is only what cannot change:
//! - An `_acpmux/events` page with a `beforeSeq` at or below the `lastSeq` it was answered with.
//!   Such a page is the newest records before `beforeSeq` (`requests/events.rs`), and every one of
//!   them was written when it was read; the log only grows past `lastSeq`, so the same ask reads
//!   the same records. Superseded tool output is decided within the page's own records
//!   (`store/superseded.rs`), and `hasMore`, `pageThrough` and `turnOpener` come from them too. A
//!   page that reads to the log's end (no `beforeSeq`, or one past `lastSeq`) is never kept.
//! - Read with this daemon's own hub identity only (`forward`): a browser device's read goes
//!   through the hub with its own credential every time (`read_hub`), so the hub decides each of
//!   its reads, and none is answered from a page another identity read.
//!
//! When a copy is not used:
//! - A newer read of the chat names another `createdAt` (another journal of the same id), or a
//!   `lastSeq` behind the copy's (a journal restore cut the log, `store/compact.rs`, and its seqs
//!   may be written again): every copy of that chat goes.
//! - It is older than [`KEEP_FOR`].
//!
//! A retention compaction rewrites a closed chat's log with every seq kept and long strings cut
//! (`store/compact.rs`): a copy read before it holds those strings whole, which is what the
//! records said. Bounds: [`MIRROR_BYTES`] in all (the least recently used page goes first) and
//! [`PAGE_BYTES`] for one page (a larger one is not kept).

use serde_json::Value;
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// What every kept page may take together.
pub(crate) const MIRROR_BYTES: usize = if cfg!(test) { 64 << 10 } else { 32 << 20 };

/// The largest page kept: a page is asked at 40 KiB (`READ_PAGE_BYTES`), but one record may be
/// larger, and a page of one such record is read again rather than held.
pub(crate) const PAGE_BYTES: usize = MIRROR_BYTES / 8;

/// How long a kept page answers.
pub(crate) const KEEP_FOR: Duration = Duration::from_secs(30 * 60);

/// One chat as a read names it: the hub host and the session key asked.
type Chat = (String, String);

/// One read: its chat and the body that crosses the hub (`body`), which holds every param the
/// answer depends on.
#[derive(Clone, Eq, Hash, PartialEq)]
pub(crate) struct Key {
    host: String,
    session: String,
    body: String,
}

impl Key {
    /// The key of `m` with `params` for `HOST/SESSION`; None for a read never kept (any but an
    /// `_acpmux/events` page).
    pub(crate) fn of(host: &str, session: &str, m: &str, params: &Value) -> Option<Self> {
        if m != crate::rpc::method::MUX_EVENTS {
            return None;
        }
        Some(Self {
            host: host.to_owned(),
            session: session.to_owned(),
            body: super::body_checked(m, params).ok()?,
        })
    }
}

#[derive(Default)]
pub(crate) struct Mirror {
    inner: Mutex<Inner>,
}

#[derive(Default)]
struct Inner {
    pages: HashMap<Key, Kept>,
    /// The newest `lastSeq` and `createdAt` read of each chat with a kept page.
    chats: HashMap<Chat, Newest>,
    bytes: usize,
    tick: u64,
}

struct Kept {
    reply: Value,
    created: Option<u64>,
    last_seq: u64,
    bytes: usize,
    at: Instant,
    used: u64,
}

#[derive(Clone, Copy)]
struct Newest {
    created: Option<u64>,
    last_seq: u64,
}

fn chat(key: &Key) -> Chat {
    (key.host.clone(), key.session.clone())
}

fn seq_of(reply: &Value) -> Option<(Option<u64>, u64)> {
    let last = reply.get("lastSeq").and_then(Value::as_u64)?;
    Some((reply.get("createdAt").and_then(Value::as_u64), last))
}

impl Mirror {
    /// The kept page for `key`, when one still answers it.
    pub(crate) fn get(&self, key: &Key) -> Option<Value> {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let newest = inner.chats.get(&chat(key)).copied();
        let kept = inner.pages.get(key)?;
        let current =
            newest.is_some_and(|n| n.created == kept.created && n.last_seq >= kept.last_seq);
        if !current || kept.at.elapsed() > KEEP_FOR {
            inner.drop_page(key);
            return None;
        }
        inner.tick += 1;
        let tick = inner.tick;
        let kept = inner.pages.get_mut(key)?;
        kept.used = tick;
        let mut reply = kept.reply.clone();
        // The newest `lastSeq` this daemon read of the chat: the page is the same, the log is not.
        if let Some(obj) = reply.as_object_mut() {
            if let Some(n) = newest {
                obj.insert("lastSeq".into(), n.last_seq.into());
            }
            obj.insert("mirror".into(), true.into());
        }
        Some(reply)
    }

    /// Notes what `reply`, the hub's answer to the events read `key` with `params`, says of its
    /// chat, and keeps the page when it cannot change.
    pub(crate) fn keep(&self, params: &Value, key: &Key, reply: &Value) {
        let Some((created, last_seq)) = seq_of(reply) else { return };
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let chat = chat(key);
        // Another journal of the id, or the log went back: nothing kept of it still holds.
        if let Some(n) = inner.chats.get(&chat).copied()
            && (n.created != created || n.last_seq > last_seq)
        {
            inner.drop_chat(&chat);
        }
        inner.chats.insert(chat.clone(), Newest { created, last_seq });
        let before = params.get("beforeSeq").and_then(Value::as_u64);
        if before.is_none_or(|before| before > last_seq) {
            inner.drop_chat_if_empty(&chat);
            return;
        }
        let Some(events) = reply.get("events").filter(|e| e.is_array()) else {
            inner.drop_chat_if_empty(&chat);
            return;
        };
        let mut page = serde_json::Map::new();
        for field in ["hasMore", "pageThrough", "createdAt", "turnOpener", "peer", "via"] {
            if let Some(value) = reply.get(field) {
                page.insert(field.to_owned(), value.clone());
            }
        }
        page.insert("events".to_owned(), events.clone());
        page.insert("lastSeq".to_owned(), last_seq.into());
        let page = Value::Object(page);
        let bytes = page.to_string().len();
        if bytes > PAGE_BYTES {
            inner.drop_chat_if_empty(&chat);
            return;
        }
        if let Some(was) = inner.pages.remove(key) {
            inner.bytes -= was.bytes;
        }
        inner.tick += 1;
        let used = inner.tick;
        inner.bytes += bytes;
        inner.pages.insert(
            key.clone(),
            Kept { reply: page, created, last_seq, bytes, at: Instant::now(), used },
        );
        while inner.bytes > MIRROR_BYTES {
            let Some(oldest) =
                inner.pages.iter().min_by_key(|(_, k)| k.used).map(|(k, _)| k.clone())
            else {
                break;
            };
            inner.drop_page(&oldest);
        }
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).pages.len()
    }
}

impl Inner {
    fn drop_page(&mut self, key: &Key) {
        if let Some(kept) = self.pages.remove(key) {
            self.bytes -= kept.bytes;
        }
        self.drop_chat_if_empty(&chat(key));
    }

    /// Forgets the newest read of a chat with no page kept, so the notes stay as many as pages.
    fn drop_chat_if_empty(&mut self, chat: &Chat) {
        if !self.pages.keys().any(|k| k.host == chat.0 && k.session == chat.1) {
            self.chats.remove(chat);
        }
    }

    fn drop_chat(&mut self, chat: &Chat) {
        let gone: Vec<Key> = self
            .pages
            .keys()
            .filter(|k| k.host == chat.0 && k.session == chat.1)
            .cloned()
            .collect();
        for key in gone {
            if let Some(kept) = self.pages.remove(&key) {
                self.bytes -= kept.bytes;
            }
        }
        self.chats.remove(chat);
    }
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "mesh_read_mirror_tests.rs"]
mod tests;
