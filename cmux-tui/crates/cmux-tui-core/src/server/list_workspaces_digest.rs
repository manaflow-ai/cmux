//! `list-workspaces-digest-v1`: a client that kept its list finds out which rows differ without
//! reading the list again.
//!
//! A phone that held 1,488 workspaces read all of them again on every launch and every
//! reconnect: about 90 s over a slow relay (4 s for each 64 KiB page), to learn that nothing
//! had changed. With `since` it asks only for what changed after its cursor, which the daemon
//! answers for as long as it runs (workspace_delta.rs). This module is for the cursor it cannot
//! answer (another daemon run, or more workspaces closed since than it holds removals for).
//!
//! A connection that declared the capability in `set-client-info` gets, with every
//! `list-workspaces` reply that came with `limit`:
//!
//! - `digests` beside the rows (`workspaces` of a page, `changed` of a delta): one
//!   [`DIGEST_BYTES`]-byte digest for each row, in the rows' order, as one base64 string. The
//!   client keeps each row's digest with the row.
//! - On `since_stale`: `order`, the id of every workspace in sidebar order, `digests` for them
//!   in that order, `groups`, the tree's identity and revisions, and a cursor (`epoch`, `seq`)
//!   of a read at or before the one the digests were made from. The client keeps the rows whose
//!   digest it holds, asks for the others by id (`rows`), drops the rows `order` does not name,
//!   and then asks `since` from that cursor for what changed meanwhile. About 9 bytes a
//!   workspace before compression, against about 900 for its row.
//!
//! `rows: [id, ...]` with `limit` answers those workspaces' rows as they are now, in the order
//! asked, up to [`LIST_WORKSPACES_PAGE_BYTES`] of rows (at least one) with their `digests`;
//! `next` is how many of the ids asked the page covers, when not all. An id that names no
//! workspace is left out.
//!
//! A digest is of the row as this connection reads it (its row shape), by a walk of the JSON
//! value with an object's keys sorted, so it does not depend on the order a reply was built in
//! or on the daemon's build. A row holds its screens', panes' and tabs' ids: when a daemon
//! restart gives those other ids, the row's digest differs and the row is read again, as it
//! must be.

use super::*;
use base64::Engine as _;

pub const LIST_WORKSPACES_DIGEST_CAPABILITY: &str = "list-workspaces-digest-v1";

/// The bytes of one row's digest: 48 bits. Two different rows of one workspace share a digest
/// once in 2.8e14.
pub(super) const DIGEST_BYTES: usize = 6;

/// FNV-1a over a walk of `value`: each node's kind, then its content, an object's keys in
/// byte order.
fn fnv(value: &Value, hash: &mut u64) {
    fn feed(hash: &mut u64, bytes: &[u8]) {
        for byte in bytes {
            *hash ^= u64::from(*byte);
            *hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
    }
    match value {
        Value::Null => feed(hash, b"n"),
        Value::Bool(on) => feed(hash, if *on { b"t" } else { b"f" }),
        Value::Number(number) => {
            feed(hash, b"#");
            feed(hash, number.to_string().as_bytes());
            feed(hash, b";");
        }
        Value::String(text) => {
            feed(hash, b"\"");
            feed(hash, &(text.len() as u64).to_le_bytes());
            feed(hash, text.as_bytes());
        }
        Value::Array(items) => {
            feed(hash, b"[");
            for item in items {
                fnv(item, hash);
            }
            feed(hash, b"]");
        }
        Value::Object(fields) => {
            feed(hash, b"{");
            let mut keys = fields.keys().collect::<Vec<_>>();
            keys.sort_unstable();
            for key in keys {
                feed(hash, &(key.len() as u64).to_le_bytes());
                feed(hash, key.as_bytes());
                if let Some(field) = fields.get(key) {
                    fnv(field, hash);
                }
            }
            feed(hash, b"}");
        }
    }
}

/// The digest of one row as the connection reads it.
pub(super) fn row_digest(row: &Value) -> [u8; DIGEST_BYTES] {
    let mut hash = 0xcbf2_9ce4_8422_2325u64;
    fnv(row, &mut hash);
    // The high bits of FNV-1a mix best.
    let bytes = hash.to_be_bytes();
    let mut digest = [0u8; DIGEST_BYTES];
    for (to, from) in digest.iter_mut().zip(bytes) {
        *to = from;
    }
    digest
}

fn encoded<'a>(rows: impl Iterator<Item = &'a Value>) -> String {
    let mut bytes = Vec::new();
    for row in rows {
        bytes.extend_from_slice(&row_digest(row));
    }
    base64::engine::general_purpose::STANDARD_NO_PAD.encode(bytes)
}

fn row_id(row: &Value) -> Option<u64> {
    row.get("id").and_then(Value::as_u64)
}

/// Adds `digests` to a reply that carries rows (a page's `workspaces`, a delta's `changed`),
/// after they took the connection's shape.
pub(in crate::server) fn add_digests(reply: &mut Value) {
    let Some(fields) = reply.as_object_mut() else { return };
    let key = if fields.get("delta") == Some(&json!(true)) { "changed" } else { "workspaces" };
    let Some(rows) = fields.get(key).and_then(Value::as_array).filter(|rows| !rows.is_empty())
    else {
        return;
    };
    let digests = encoded(rows.iter());
    fields.insert("digests".into(), json!(digests));
}

/// The whole tree's rows in `shape`, by id.
fn shaped_rows(
    mux: &Mux,
    shape: tree_json::RowShape,
) -> anyhow::Result<(Value, HashMap<u64, Value>)> {
    let mut tree = list_workspaces_reply(mux)?;
    let rows = match tree.as_object_mut().and_then(|fields| fields.remove("workspaces")) {
        Some(Value::Array(rows)) => rows,
        _ => Vec::new(),
    };
    let rows = rows
        .into_iter()
        .filter_map(|mut row| {
            shape.apply(&mut row);
            Some((row_id(&row)?, row))
        })
        .collect();
    Ok((tree, rows))
}

/// The `since_stale` reply for a connection that declared the capability: which workspaces
/// there are, in sidebar order, and the digest of each one's row.
///
/// The cursor is read first, then the order, then the tree: a `since` from this cursor says
/// every row that changed after the digests were made, and some that changed just before.
pub(in crate::server) fn stale_with_digests(
    mux: &Mux,
    shape: tree_json::RowShape,
) -> anyhow::Result<Value> {
    mux.revalidate_git_heads();
    // The ring reads the tree as it is now: the cursor given is past every change the digests
    // already show, so the `since` after the rows does not send them again. The first read
    // makes the ring's baseline when it has none; the order is then noted with it, so the cursor
    // given holds this order.
    let read =
        || mux.workspace_delta.cursor_now(|| mux.tree_revision(), || list_workspaces_reply(mux));
    read()?;
    let order = list_workspaces_snapshot::sidebar_ids(mux)?;
    mux.workspace_delta.note_sidebar(list_workspaces_snapshot::order_digest(&order));
    let cursor = read()?;
    let (tree, rows) = shaped_rows(mux, shape)?;
    // A workspace closed between the order and the tree has no row: it is left out of both.
    let present = order.iter().filter_map(|id| rows.get(id)).collect::<Vec<_>>();
    let mut reply = json!({
        "since_stale": true,
        "workspaces": [],
        "epoch": cursor.epoch,
        "seq": cursor.seq,
        "order": present.iter().filter_map(|row| row_id(row)).collect::<Vec<_>>(),
        "digests": encoded(present.iter().copied()),
        "total": present.len(),
    });
    for key in [
        "groups",
        "workspace_revision",
        "pane_revision",
        "terminal_revision",
        "registry_id",
        "generation",
    ] {
        if let Some(value) = tree.get(key) {
            reply.set(key, value.clone());
        }
    }
    Ok(reply)
}

/// `rows` with `limit`: the rows of the workspaces `ids` name, as they are now, in the order
/// asked.
pub(in crate::server) fn rows_page(
    mux: &Mux,
    ids: &[u64],
    shape: tree_json::RowShape,
) -> anyhow::Result<Value> {
    mux.revalidate_git_heads();
    let (tree, mut rows) = shaped_rows(mux, shape)?;
    let mut page = Vec::new();
    let mut bytes = 0usize;
    let mut covered = 0usize;
    for id in ids {
        if let Some(row) = rows.remove(id) {
            let size = serde_json::to_vec(&row).map_or(0, |line| line.len()) + 1;
            if !page.is_empty() && bytes + size > LIST_WORKSPACES_PAGE_BYTES {
                break;
            }
            bytes += size;
            page.push(row);
        }
        covered += 1;
    }
    let mut reply = json!({"total": ids.len()});
    for key in
        ["workspace_revision", "pane_revision", "terminal_revision", "registry_id", "generation"]
    {
        if let Some(value) = tree.get(key) {
            reply.set(key, value.clone());
        }
    }
    if covered < ids.len() {
        reply.set("next", json!(covered));
    }
    reply.set("workspaces", Value::Array(page));
    Ok(reply)
}

#[cfg(test)]
#[path = "list_workspaces_digest_tests.rs"]
mod list_workspaces_digest_tests;
