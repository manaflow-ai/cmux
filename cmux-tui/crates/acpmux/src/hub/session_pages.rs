//! Part of `Hub`; see `hub/mod.rs`. Keyset pages of the session list, shared by
//! `_acpmux/sessions` and `_acpmux/watch`.
//!
//! The list is newest first by `updatedAt`, then by `sessionId`. A client that
//! sends `limit` gets that many sessions and a `nextCursor` naming the last one
//! (null when the list is done); `cursor` starts the page after the session it
//! names. A session that moves to the top or leaves meanwhile neither repeats
//! nor skips another one; one that moves to the top before its page is read is
//! not in a later page, and reaches a watching client as `_acpmux/session_changed`.
//! Without `limit` the reply is the whole list, as before, unless it is too large for one
//! message: then it goes in pages by size, each with the `nextCursor` of the rest
//! (`list_guard::bounded`, [`byte_page`]). `orderBy: "sessionId"`
//! opts into stable ID ordering, so updates cannot move an unread session past
//! the cursor (used by the quit census, which does not subscribe to changes).
//!
//! `peer`, `status`, `localOnly`, `topLevelOnly`, `activeOnly` and `excludeStatus` narrow the list before it
//! is paged (`topLevelOnly`: no side chat and no session another chat's agent started, the rows a
//! chat list shows on their own, `session_order::top_level_summary`). A caller that only needs this daemon's live sessions can therefore
//! avoid walking the peer mirror. Only
//! `_acpmux/sessions` takes them: a watch streams every session's changes, so
//! a filtered first page would promise a scope its events do not keep
//! (`refuse_watch_filters`).

use super::*;
pub(crate) use crate::session_order::{PageRow, sort_session_summaries};
use cmux_tui_util::sort::SliceSortErased as _;

/// The session list reply for `params`: `{sessions}` without `limit`,
/// `{sessions, nextCursor}` with it.
#[cfg(test)]
pub(crate) fn session_list_reply(sorted: Vec<Value>, params: &Value) -> Result<Value, RpcError> {
    session_list_reply_borrowed(&sorted, params)
}

/// Pick rows by reference, then clone only rows actually returned: the reference a page built
/// from its own rows is checked against.
#[cfg(test)]
pub(crate) fn session_list_reply_borrowed(
    sorted: &[Value],
    params: &Value,
) -> Result<Value, RpcError> {
    let picked = pick_page(sorted, params)?;
    let rows = picked.rows.iter().filter_map(|&at| sorted.get(at)).cloned().collect();
    Ok(page(rows, picked.next))
}

/// The rows a session list request picks of `sorted` (in list order, [`sort_session_summaries`]),
/// by their place in it, in reply order, and the reply's `nextCursor`: `None` when the reply has
/// none (no `limit`), else the cursor or null.
pub(crate) struct Picked {
    pub(crate) rows: Vec<usize>,
    pub(crate) next: Option<Value>,
}

/// The page `params` asks for of `sorted`: its filters, cursor, order and `limit`, as the
/// module doc says. It reads only each row's [`PageRow`] keys, so the rows need not be built.
pub(crate) fn pick_page<R: PageRow>(sorted: &[R], params: &Value) -> Result<Picked, RpcError> {
    let limit = match params.get("limit") {
        None | Some(Value::Null) => None,
        Some(v) => Some(
            v.as_u64()
                .filter(|&n| n > 0)
                .ok_or_else(|| RpcError::invalid_params("limit must be a positive integer"))?,
        ),
    };
    let order = text_filter(params, "orderBy")?;
    if order.is_some_and(|value| value != "sessionId") {
        return Err(RpcError::invalid_params("orderBy must be sessionId"));
    }
    let cursor = if order.is_some() {
        None
    } else {
        match params.get("cursor") {
            None | Some(Value::Null) => None,
            Some(Value::String(text)) => Some(SessionCursor::parse(text).ok_or_else(|| {
                RpcError::invalid_params(format!("cursor {text:?} is not a cursor"))
            })?),
            Some(_) => return Err(RpcError::invalid_params("cursor must be a string")),
        }
    };
    let peer = text_filter(params, "peer")?;
    let status = text_filter(params, "status")?;
    let local_only = bool_filter(params, "localOnly")?;
    let top_level_only = bool_filter(params, "topLevelOnly")?;
    if order.is_some() && !local_only {
        return Err(RpcError::invalid_params("orderBy sessionId requires localOnly"));
    }
    // A census (`session_order::active_summary`): this daemon's facts only, so `localOnly`.
    let active_only = bool_filter(params, "activeOnly")?;
    if active_only && !local_only {
        return Err(RpcError::invalid_params("activeOnly requires localOnly"));
    }
    let excluded = status_filter(params, "excludeStatus")?;
    let selected: Vec<usize> = sorted
        .iter()
        .enumerate()
        .filter(|(_, s)| peer.is_none_or(|p| s.peer() == Some(p)))
        .filter(|(_, s)| status.is_none_or(|st| s.status() == Some(st)))
        .filter(|(_, s)| !local_only || s.peer().is_none())
        .filter(|(_, s)| !top_level_only || s.top_level())
        .filter(|(_, s)| !active_only || s.active())
        .filter(|(_, s)| s.status().is_none_or(|st| !excluded.contains(&st)))
        .map(|(at, _)| at)
        .collect();
    if order.is_some() {
        return session_id_page(sorted, selected, params, limit);
    }
    let start = cursor.map_or(0, |c| c.start(sorted, &selected));
    let mut rows: Vec<usize> = selected.into_iter().skip(start).collect();
    let Some(limit) = limit else {
        return Ok(Picked { rows, next: None });
    };
    let limit = usize::try_from(limit).unwrap_or(usize::MAX);
    let next = if rows.len() > limit {
        rows.truncate(limit);
        rows.last().and_then(|&last| sorted.get(last)).map(cursor_after)
    } else {
        None
    };
    Ok(Picked { rows, next: Some(next.map_or(Value::Null, Value::String)) })
}

/// Where a newest-first page of `params` may start in the list, by `updatedAt`: from its top
/// (`Some(None)`), or from the first row no newer than its `k` cursor's session
/// (`Some(Some(at))`); every row before that is newer than the cursor, so none is on the page
/// ([`SessionCursor::start`]). None for any other cursor: the page is picked from the whole list,
/// which answers its error.
pub(crate) fn page_from(params: &Value) -> Option<Option<u64>> {
    match params.get("cursor") {
        None | Some(Value::Null) => Some(None),
        Some(Value::String(text)) => {
            let cursor = SessionCursor::parse(text)?;
            // A clamped stamp stands for every row at or past it, which sort first.
            Some((cursor.updated_ms < MAX_STAMP).then_some(cursor.updated_ms))
        }
        Some(_) => None,
    }
}

/// Whether `row` is the session `params`' `k` cursor names (its `updatedAt` and id key), the row a
/// page after it starts past ([`SessionCursor::start`]).
pub(crate) fn names_cursor<R: PageRow + ?Sized>(params: &Value, row: &R) -> bool {
    params
        .get("cursor")
        .and_then(Value::as_str)
        .and_then(SessionCursor::parse)
        .is_some_and(|cursor| stamp(row) == cursor.updated_ms && row_key(row) == cursor.key)
}

/// A page cut by bytes rather than by count, for a reply that has no `limit` to page by (ACP's
/// `session/list`): of the rows whose paging `keys` are given, those after `cursor` (a
/// `nextCursor` of this list) that `row` makes and whose `size`s fit in `budget`, at least one,
/// and the cursor after the last of them when rows are left. Only the page's rows are made.
///
/// Pages go in the order of [`page_key`], a hash of each row's `sessionId` and `peer`, not
/// newest first, and the cursor is that hash, 33 bytes whatever the ids: a session that
/// updates or leaves while a client pages moves no other, so none is skipped or repeated. A
/// row listed twice (one id, one peer) comes once. A page never ends between rows of one hash,
/// which two different rows share only if 128-bit hashes collide.
pub(crate) fn byte_page<K: PageRow, R>(
    keys: &[K],
    cursor: Option<&str>,
    budget: usize,
    row: impl Fn(usize) -> R,
    size: impl Fn(&R) -> usize,
) -> Result<(Vec<R>, Option<String>), RpcError> {
    byte_page_in(keys, cursor, budget, row, size, false)
}

/// [`byte_page`] that emits own-only cursors (`ho<32 hex>`) when `own_only` is set, so follow-up
/// `_acpmux/sessions {cursor}` pages keep reading only this daemon's own rows.
pub(crate) fn byte_page_in<K: PageRow, R>(
    keys: &[K],
    cursor: Option<&str>,
    budget: usize,
    row: impl Fn(usize) -> R,
    size: impl Fn(&R) -> usize,
    own_only: bool,
) -> Result<(Vec<R>, Option<String>), RpcError> {
    let after = match cursor {
        None => None,
        Some(text) => Some(
            text.strip_prefix("ho")
                .or_else(|| text.strip_prefix('h'))
                .filter(|hex| hex.len() == 32)
                .and_then(|hex| u128::from_str_radix(hex, 16).ok())
                .ok_or_else(|| {
                    RpcError::invalid_params(format!("cursor {text:?} is not a cursor"))
                })?,
        ),
    };
    let pair = |at: usize| keys.get(at).map(|key| (session_id(key), peer(key)));
    let mut order: Vec<(u128, usize)> = keys
        .iter()
        .enumerate()
        .map(|(at, key)| (page_key(key), at))
        .filter(|(hash, _)| after.is_none_or(|after| *hash > after))
        .collect();
    // Stable, so of a row listed twice the first is kept.
    order.sort_by_erased(|(a, at), (b, bt)| a.cmp(b).then_with(|| pair(*at).cmp(&pair(*bt))));
    order.dedup_by(|(_, at), (_, bt)| pair(*at) == pair(*bt));
    let (mut page, mut used, mut last) = (Vec::new(), 0_usize, None);
    for &(hash, at) in &order {
        let value = row(at);
        // One more byte for the comma between rows.
        let bytes = size(&value).saturating_add(1);
        let total = used.saturating_add(bytes);
        if last.is_some_and(|last| last != hash) && total > budget {
            break;
        }
        (used, last) = (total, Some(hash));
        page.push(value);
    }
    let prefix = byte_cursor_prefix(own_only);
    let next =
        (page.len() < order.len()).then(|| format!("{prefix}{:032x}", last.unwrap_or_default()));
    Ok((page, next))
}

/// IDs are immutable: an unread session updating between pages cannot be lost.
fn session_id_page<R: PageRow>(
    sorted: &[R],
    mut rows: Vec<usize>,
    params: &Value,
    limit: Option<u64>,
) -> Result<Picked, RpcError> {
    let after = match params.get("cursor") {
        None | Some(Value::Null) => None,
        Some(Value::String(text)) => Some(
            text.strip_prefix("s:")
                .filter(|id| !id.is_empty())
                .ok_or_else(|| RpcError::invalid_params("cursor is not a sessionId cursor"))?,
        ),
        Some(_) => return Err(RpcError::invalid_params("cursor must be a string")),
    };
    let id = |at: usize| sorted.get(at).map_or("", PageRow::session_id);
    rows.retain(|&at| after.is_none_or(|after| id(at) > after));
    rows.sort_by_erased(|&a, &b| id(a).cmp(id(b)));
    let Some(limit) = limit else {
        return Ok(Picked { rows, next: None });
    };
    let limit = usize::try_from(limit).unwrap_or(usize::MAX);
    let next = if rows.len() > limit {
        rows.truncate(limit);
        rows.last().map(|&last| Value::String(format!("s:{}", id(last))))
    } else {
        None
    };
    Ok(Picked { rows, next: Some(next.unwrap_or(Value::Null)) })
}

/// `{sessions, nextCursor?}`, moving the sessions in: `json!` would deep-copy the whole list.
#[cfg(test)]
fn page(sessions: Vec<Value>, next: Option<Value>) -> Value {
    let mut reply = serde_json::Map::new();
    reply.insert("sessions".to_owned(), Value::Array(sessions));
    if let Some(next) = next {
        reply.insert("nextCursor".to_owned(), next);
    }
    Value::Object(reply)
}

/// A string filter param: absent, null or empty is no filter (the schema allows all three);
/// another type is refused.
fn text_filter<'a>(params: &'a Value, name: &str) -> Result<Option<&'a str>, RpcError> {
    match params.get(name) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(text)) => Ok((!text.is_empty()).then_some(text.as_str())),
        Some(_) => Err(RpcError::invalid_params(format!("{name} must be a string"))),
    }
}

pub(crate) fn bool_filter(params: &Value, name: &str) -> Result<bool, RpcError> {
    match params.get(name) {
        None | Some(Value::Null) => Ok(false),
        Some(Value::Bool(value)) => Ok(*value),
        Some(_) => Err(RpcError::invalid_params(format!("{name} must be a boolean"))),
    }
}

fn status_filter<'a>(params: &'a Value, name: &str) -> Result<Vec<&'a str>, RpcError> {
    match params.get(name) {
        None | Some(Value::Null) => Ok(Vec::new()),
        Some(Value::Array(values)) => values
            .iter()
            .map(|value| {
                value
                    .as_str()
                    .ok_or_else(|| RpcError::invalid_params(format!("{name} must contain strings")))
            })
            .collect(),
        Some(_) => Err(RpcError::invalid_params(format!("{name} must be an array"))),
    }
}

/// `_acpmux/watch` refuses `peer` and `status`: its events cover every session.
pub(crate) fn refuse_watch_filters(params: &Value) -> Result<(), RpcError> {
    for name in [
        "peer",
        "status",
        "localOnly",
        "topLevelOnly",
        "activeOnly",
        "pendingOnly",
        "excludeStatus",
        "orderBy",
    ] {
        if matches!(name, "localOnly" | "topLevelOnly" | "activeOnly" | "pendingOnly") {
            if bool_filter(params, name)? {
                return Err(RpcError::invalid_params(format!(
                    "{name} filters _acpmux/sessions only: a watch streams every session"
                )));
            }
            continue;
        }
        if name == "excludeStatus" {
            if !status_filter(params, name)?.is_empty() {
                return Err(RpcError::invalid_params(format!(
                    "{name} filters _acpmux/sessions only: a watch streams every session"
                )));
            }
            continue;
        }
        if text_filter(params, name)?.is_some() {
            return Err(RpcError::invalid_params(format!(
                "{name} filters _acpmux/sessions only: a watch streams every session"
            )));
        }
    }
    Ok(())
}

/// The `cursor` that starts a page after `session`, the `nextCursor` a page ending on it carries:
/// for a client that stops in the middle of a page (`acpmux ls --limit` with a filter of its own).
/// A daemon whose cursor keys differ starts at the first session no newer than it
/// ([`SessionCursor::start`]): one of that same millisecond may repeat, none is skipped.
pub(crate) fn cursor_after<R: PageRow + ?Sized>(session: &R) -> String {
    SessionCursor::after(session).to_text()
}

/// After the session updated at `updated_ms` whose id and peer hash to `key` ([`row_key`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct SessionCursor {
    updated_ms: u64,
    key: u64,
}

impl SessionCursor {
    fn after<R: PageRow + ?Sized>(session: &R) -> Self {
        Self { updated_ms: stamp(session), key: row_key(session) }
    }

    /// `k<stamp hex>.<id hash hex>`: at most 30 characters (the app passes at most 32).
    fn to_text(self) -> String {
        format!("k{:x}.{:016x}", self.updated_ms, self.key)
    }

    fn parse(text: &str) -> Option<Self> {
        let (updated, key) = text.strip_prefix('k')?.split_once('.')?;
        if updated.is_empty() || updated.len() > 12 || key.is_empty() || key.len() > 16 {
            return None;
        }
        Some(Self {
            updated_ms: u64::from_str_radix(updated, 16).ok()?,
            key: u64::from_str_radix(key, 16).ok()?,
        })
    }

    /// Where the page starts in `selected` (places in `sorted`). The named session gone or
    /// moved, the page starts at the first session no newer than it was: one updated in
    /// that same millisecond may repeat, none is skipped.
    fn start<R: PageRow>(self, sorted: &[R], selected: &[usize]) -> usize {
        let row = |at: &usize| sorted.get(*at);
        selected
            .iter()
            .position(|at| {
                row(at).is_some_and(|s| stamp(s) == self.updated_ms && row_key(s) == self.key)
            })
            .map(|at| at + 1)
            .unwrap_or_else(|| {
                selected
                    .iter()
                    .position(|at| row(at).is_some_and(|s| stamp(s) <= self.updated_ms))
                    .unwrap_or(selected.len())
            })
    }
}

fn updated_ms<R: PageRow + ?Sized>(session: &R) -> u64 {
    session.updated_ms()
}

/// The cursor's timestamp: `updatedAt` clamped to 12 hex digits (year 10889), the same in the
/// cursor and in both comparisons, so a huge stamp still matches its own cursor and the cursor
/// stays at most 30 characters.
fn stamp<R: PageRow + ?Sized>(session: &R) -> u64 {
    updated_ms(session).min(MAX_STAMP)
}

const MAX_STAMP: u64 = 0xffff_ffff_ffff;

fn session_id<R: PageRow + ?Sized>(session: &R) -> &str {
    session.session_id()
}

fn peer<R: PageRow + ?Sized>(session: &R) -> Option<&str> {
    session.peer()
}

/// Where a row stands in [`byte_page`]'s order: two FNV-1a hashes of its `sessionId` and
/// `peer` ([`row_key`]'s bytes), the same in every daemon run.
fn page_key<R: PageRow + ?Sized>(session: &R) -> u128 {
    page_key_of(session_id(session), peer(session))
}

/// [`page_key`] of the row with session id `id` and peer `peer`: what the list indexes keep each
/// row under (`list_order.rs`, `remote_rows.rs`), so a byte page reads its own rows in order.
pub(crate) fn page_key_of(id: &str, peer: Option<&str>) -> u128 {
    let bytes = || {
        id.bytes().chain(peer.map(|p| std::iter::once(0).chain(p.bytes())).into_iter().flatten())
    };
    let high = fnv(0xcbf2_9ce4_8422_2325, bytes());
    let low = fnv(0x6c62_272e_07bb_0142, bytes());
    (u128::from(high) << 64) | u128::from(low)
}

/// The page key after which an `h` cursor of [`byte_page`] starts, with nothing after it (no
/// `~k` filter); None for any other cursor.
pub(crate) const fn byte_cursor_prefix(own_only: bool) -> &'static str {
    if own_only { "ho" } else { "h" }
}

pub(crate) fn hash_cursor(params: &Value) -> Option<u128> {
    let text = params.get("cursor")?.as_str()?;
    let hex = text.strip_prefix('h').filter(|hex| hex.len() == 32)?;
    u128::from_str_radix(hex, 16).ok()
}

/// An own-only byte-page cursor (`ho<32 hex>`), emitted for a peer link's multi-page watch list so
/// follow-up `_acpmux/sessions {cursor}` pages never serialize or transmit mirrored peer rows.
pub(crate) fn own_hash_cursor(params: &Value) -> Option<u128> {
    let text = params.get("cursor")?.as_str()?;
    let hex = text.strip_prefix("ho").filter(|hex| hex.len() == 32)?;
    u128::from_str_radix(hex, 16).ok()
}

/// Whether `params` carries an own-only byte-page cursor (`ho<32 hex>` or `ho<32 hex>~...`).
pub(crate) fn is_own_byte_cursor(params: &Value) -> bool {
    let Some(text) = params.get("cursor").and_then(Value::as_str) else {
        return false;
    };
    let head = text.split_once('~').map_or(text, |(h, _)| h);
    head.strip_prefix("ho")
        .filter(|hex| hex.len() == 32)
        .and_then(|hex| u128::from_str_radix(hex, 16).ok())
        .is_some()
}

/// FNV-1a of the session id, then, for a peer's row, a NUL and the peer's name: the same in
/// every daemon run, and this daemon's own rows keep the key they had before peers were in it.
fn row_key<R: PageRow + ?Sized>(session: &R) -> u64 {
    fnv(0xcbf2_9ce4_8422_2325, row_key_bytes(session))
}

fn row_key_bytes<R: PageRow + ?Sized>(session: &R) -> impl Iterator<Item = u8> + '_ {
    let peer = peer(session).map(|p| std::iter::once(0).chain(p.bytes()));
    session_id(session).bytes().chain(peer.into_iter().flatten())
}

fn fnv(basis: u64, bytes: impl Iterator<Item = u8>) -> u64 {
    bytes.fold(basis, |hash, byte| (hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3))
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "session_pages_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "session_pages_bench_tests.rs"]
mod narrow_read_tests;
