//! `_acpmux/rows` and the live row patches (`_acpmux/rows_patch`): each chat's row table, kept
//! in the hub for the chats a client reads rows of, caught up from the log on each read and on
//! each live record, and the recent patches a following connection has not been sent yet.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};

use super::fold::{Patch, PatchSink, RowTable};
use super::page::{DEFAULT_ROW_PAGE_BYTES, RowsCursor};
use crate::no_panic::LockExt;
use crate::rpc::RpcError;
use crate::store::EventRecord;

/// How many chats' tables the hub keeps; the least recently read goes first.
const TABLES_KEPT: usize = 16;
/// How many bytes of recent patches a table keeps for connections that follow it. A connection
/// further behind is told it lagged and reads a page again.
const PATCH_BYTES_KEPT: usize = 2 << 20;

/// Bounded byte-budgeted ring of recent patches for following connections.
#[derive(Default)]
struct RecentPatches {
    ring: VecDeque<(Patch, usize)>,
    bytes: usize,
}

impl RecentPatches {
    /// Streams one patch into the ring, evicting oldest entries before pushing so transient
    /// heap and backing `VecDeque` capacity stay bounded by [`PATCH_BYTES_KEPT`] even during
    /// full-log catch-up.
    fn push_patch(&mut self, p: Patch) {
        let bytes = patch_bytes(&p);
        while self.bytes.saturating_add(bytes) > PATCH_BYTES_KEPT
            && let Some((_, old_bytes)) = self.ring.pop_front()
        {
            self.bytes = self.bytes.saturating_sub(old_bytes);
        }
        if bytes <= PATCH_BYTES_KEPT {
            self.bytes = self.bytes.saturating_add(bytes);
            self.ring.push_back((p, bytes));
        }
        if self.ring.capacity() > 64 && self.ring.capacity() > self.ring.len().saturating_mul(4) {
            self.ring.shrink_to(self.ring.len().saturating_mul(2).max(32));
        }
    }
}

impl PatchSink for RecentPatches {
    fn push(&mut self, patch: Patch) {
        self.push_patch(patch);
    }
}

/// One chat's table and its recent patches.
#[derive(Default)]
pub struct Folded {
    table: RowTable,
    recent: RecentPatches,
}

impl Folded {
    /// The patches after version `from`, or None when the oldest kept is past it.
    fn since(&self, from: u64) -> Option<Vec<Patch>> {
        if from >= self.table.version() {
            return Some(Vec::new());
        }
        let oldest = self.recent.ring.front()?.0.version();
        if oldest > from.saturating_add(1) {
            return None;
        }
        let start = self.recent.ring.partition_point(|(p, _)| p.version() <= from);
        let mut out = Vec::with_capacity(self.recent.ring.len().saturating_sub(start));
        for (p, _) in self.recent.ring.range(start..) {
            out.push(p.clone());
        }
        Some(out)
    }
}

fn patch_bytes(p: &Patch) -> usize {
    match p {
        Patch::Append { text, .. } | Patch::Text { text, .. } => text.len().saturating_add(64),
        Patch::Insert { row, .. } => row.text.len().saturating_add(512),
        Patch::Head { .. } => 512,
    }
}

/// The hub's row tables, by chat id.
#[derive(Default)]
pub struct RowsCache {
    tables: Mutex<std::collections::VecDeque<(String, Arc<Mutex<Folded>>)>>,
}

impl RowsCache {
    /// Chat `id`'s table, made empty if the hub holds none; it becomes the most recently read.
    fn table(&self, id: &str) -> Arc<Mutex<Folded>> {
        let mut tables = self.tables.lock_or_recover();
        let found = tables.iter().position(|(chat, _)| chat == id);
        let entry = found
            .and_then(|at| tables.remove(at))
            .unwrap_or_else(|| (id.to_owned(), Arc::default()));
        let table = entry.1.clone();
        tables.push_back(entry);
        if tables.len() > TABLES_KEPT {
            tables.pop_front();
        }
        table
    }

    /// Chat `id`'s table if the hub holds one, without making it the most recently read.
    fn held(&self, id: &str) -> Option<Arc<Mutex<Folded>>> {
        let tables = self.tables.lock_or_recover();
        tables.iter().find(|(chat, _)| chat == id).map(|(_, t)| t.clone())
    }
}

/// What the row tables read from the hub: its cache of them, and a chat's log. The hub
/// implements it (`hub/rows_source.rs`); this module, below the hub, names only this.
pub trait RowsSource {
    /// The hub's row tables.
    fn rows_cache(&self) -> &RowsCache;
    /// Visits chat `id`'s records past `after` in order until `visit` returns false
    /// (`Hub::scan_events`).
    fn scan_log(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> anyhow::Result<()>;
}

/// Folds chat `id`'s records past the table's newest into it, streaming patches directly into
/// the bounded ring without buffering the full history in memory.
fn catch_up(hub: &impl RowsSource, id: &str, folded: &mut Folded) -> Result<(), RpcError> {
    let after = folded.table.last_seq();
    let Folded { table, recent } = folded;
    hub.scan_log(id, after, &mut |rec| {
        table.apply_into(&rec, recent);
        true
    })
    .map_err(|e| RpcError::internal(format!("rows: read the log: {e}")))?;
    Ok(())
}

/// A connection that follows a chat's rows: the newest version it was sent.
#[derive(Debug, Default)]
pub struct Following {
    sent: Mutex<u64>,
}

/// `_acpmux/rows {sessionId, afterSeq | beforeSeq, maxBytes, follow}`: one page of the chat's
/// rows (`page.rs`). With neither cursor, the newest rows. `follow` asks for the patches after
/// the page on the live stream; the caller keeps the returned `Following` on its subscription.
pub fn read(
    hub: &impl RowsSource,
    id: &str,
    params: &Value,
) -> Result<(Value, Option<Arc<Following>>), RpcError> {
    let seq = |key: &str| -> Result<Option<u64>, RpcError> {
        match params.get(key) {
            None | Some(Value::Null) => Ok(None),
            Some(v) => v.as_u64().map(Some).ok_or_else(|| {
                RpcError::invalid_params(format!("{key} must be a non-negative integer"))
            }),
        }
    };
    let cursor = match (seq("afterSeq")?, seq("beforeSeq")?) {
        (Some(_), Some(_)) => {
            return Err(RpcError::invalid_params("name afterSeq or beforeSeq, not both"));
        }
        (Some(after), None) => RowsCursor::After(after),
        (None, Some(before)) => RowsCursor::Before(before),
        (None, None) => RowsCursor::Before(u64::MAX),
    };
    let max = params
        .get("maxBytes")
        .and_then(Value::as_u64)
        .map_or(DEFAULT_ROW_PAGE_BYTES, |b| usize::try_from(b).unwrap_or(usize::MAX));
    let follow = params.get("follow").and_then(Value::as_bool) == Some(true);
    let table = hub.rows_cache().table(id);
    let mut folded = table.lock_or_recover();
    catch_up(hub, id, &mut folded)?;
    let page = folded.table.page(cursor, max);
    let following = follow.then(|| Arc::new(Following { sent: Mutex::new(page.version) }));
    let mut reply = serde_json::to_value(&page)
        .map_err(|e| RpcError::internal(format!("rows: encode the page: {e}")))?;
    if let Some(o) = reply.as_object_mut() {
        o.insert("sessionId".into(), json!(id));
    }
    Ok((reply, following))
}

/// What a following connection is sent for live record `rec` of chat `id`: one
/// `_acpmux/rows_patch` params with the patches it has not had, or `_acpmux/rows_lagged` params
/// when they are no longer kept. None: nothing new.
pub fn live(
    hub: &impl RowsSource,
    id: &str,
    rec: &EventRecord,
    following: &Following,
) -> Option<(&'static str, Value)> {
    let table = hub.rows_cache().held(id)?;
    let mut folded = table.lock_or_recover();
    if folded.table.last_seq().saturating_add(1) == rec.seq {
        let Folded { table, recent } = &mut *folded;
        table.apply_into(rec, recent);
    } else if folded.table.last_seq() < rec.seq && catch_up(hub, id, &mut folded).is_err() {
        return None;
    }
    let mut sent = following.sent.lock_or_recover();
    let version = folded.table.version();
    match folded.since(*sent) {
        Some(patches) if patches.is_empty() => None,
        Some(patches) => {
            *sent = version;
            Some((
                crate::rpc::method::MUX_ROWS_PATCH,
                json!({"sessionId": id, "version": version, "lastSeq": folded.table.last_seq(), "patches": patches}),
            ))
        }
        None => {
            *sent = version;
            Some((
                crate::rpc::method::MUX_ROWS_LAGGED,
                json!({"sessionId": id, "version": version, "lastSeq": folded.table.last_seq()}),
            ))
        }
    }
}

/// The rows of chat `id`'s table, if the hub holds one; for tests.
#[cfg(test)]
pub fn held_rows(hub: &impl RowsSource, id: &str) -> Option<Vec<super::Row>> {
    let table = hub.rows_cache().held(id)?;
    let folded = table.lock_or_recover();
    Some(folded.table.rows().to_vec())
}

#[cfg(test)]
pub(super) fn kept_patches(folded: &Folded) -> usize {
    folded.recent.ring.len()
}

#[cfg(test)]
pub(super) fn recent_capacity(folded: &Folded) -> usize {
    folded.recent.ring.capacity()
}

#[cfg(test)]
pub(super) fn folded_with(records: &[EventRecord]) -> Folded {
    let mut folded = Folded::default();
    let Folded { table, recent } = &mut folded;
    for rec in records {
        table.apply_into(rec, recent);
    }
    folded
}

#[cfg(test)]
pub(super) fn since(folded: &Folded, from: u64) -> Option<Vec<Patch>> {
    folded.since(from)
}

#[cfg(test)]
pub(super) fn version(folded: &Folded) -> u64 {
    folded.table.version()
}
