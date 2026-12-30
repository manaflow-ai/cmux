//! Reading a chat's log: a page of its events (`_acpmux/events`) and an image one of its prompts
//! sent (`_acpmux/attachment`, `hub/prompt_images.rs`).

use super::*;
use crate::hub::page_replies;

/// Wire view of one `EventRecord` in an `_acpmux/events` page, serialized directly without
/// allocating an intermediate `serde_json::Map` per record.
#[derive(serde::Serialize)]
struct EventWire<'a> {
    #[serde(rename = "sessionId", skip_serializing_if = "Option::is_none")]
    session_id: Option<&'a str>,
    seq: u64,
    at: u64,
    dir: &'a str,
    kind: &'a str,
    msg: &'a Value,
}

#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct EmptySeenReply {
    last_seq: u64,
    events: [(); 0],
    has_more: bool,
    page_through: u64,
    created_at: u64,
    seen_seq: Option<u64>,
}

#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct PromptIndexReply<'a> {
    last_seq: u64,
    events: &'a [EventWire<'a>],
    has_more: bool,
    page_through: u64,
    created_at: u64,
}

#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct TurnWindowReply<'a> {
    last_seq: u64,
    events: &'a [EventWire<'a>],
    has_more: bool,
    page_through: u64,
    created_at: u64,
    turns: usize,
    cursor: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    turn_opener: Option<Option<Value>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    lean: Option<bool>,
}

#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct EventsPageReply<'a> {
    last_seq: u64,
    events: &'a [EventWire<'a>],
    has_more: bool,
    page_through: u64,
    created_at: u64,
    log_stamp: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    seen_seq: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    lean: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    turn_opener: Option<Option<Value>>,
}

fn serialize_reply<T: serde::Serialize>(reply: &T) -> Result<Arc<String>, RpcError> {
    serde_json::to_string(reply)
        .map(Arc::new)
        .map_err(|e| RpcError::internal(format!("serialize events reply: {e}")))
}

fn prepare_wire<'a>(
    session_id: &'a str,
    records: &'a mut [crate::store::EventRecord],
    lean: bool,
) -> Vec<EventWire<'a>> {
    for rec in records.iter_mut() {
        crate::hub::image_size::fill_record_sizes(&rec.kind, &mut rec.msg);
    }
    let sid = (!lean).then_some(session_id);
    records
        .iter()
        .map(|r| EventWire {
            session_id: sid,
            seq: r.seq,
            at: r.at,
            dir: &r.dir,
            kind: &r.kind,
            msg: &r.msg,
        })
        .collect()
}

pub(super) async fn dispatch_conn(
    hub: &Arc<Hub>,
    conn: &Arc<Conn>,
    method: &str,
    params: &Value,
) -> Result<Value, RpcError> {
    let has_after_hash = method == method::MUX_EVENTS
        && crate::hub::migration_fence::parse_after_hash_param(params)?.is_some();
    let needs_epoch = crate::hub::migration_fence::parse_ownership_epoch_param(params)?.is_some()
        || has_after_hash;
    if needs_epoch {
        let s = hub.resolve(session_key(params)?)?;
        hub.session_log(&s).await;
    }
    // Wait without occupying a blocking thread. Queued reads of the same page can use
    // the cached reply while the log stays unchanged.
    let slot_key = (method == method::MUX_EVENTS).then(|| page_replies::key(params));
    let _read = match &slot_key {
        Some(key) => hub.page_replies.read_slot(key).await,
        None => None,
    };
    let caller = conn.caller();
    // Direct pre-serialized wire send for non-peer, non-dual `_acpmux/events` reads: avoids
    // building/cloning/re-serializing a `serde_json::Value` DOM on both cache hits and misses.
    let direct_serialized = method == method::MUX_EVENTS
        && !has_after_hash
        && conn.raw_text
        && conn.origin != Origin::Peer
        && super::super::dual_requests::key_of(Some(params)).is_none();
    if direct_serialized {
        let in_order = super::super::outbound::asks_in_order(method, Some(params));
        let (hub, params, caller, slot_key) =
            (Arc::clone(hub), params.clone(), caller.map(str::to_owned), slot_key.clone());
        let text = run_blocking(move || {
            handle_serialized(&hub, &params, caller.as_deref(), slot_key.as_deref())
        })
        .await?;
        return super::super::list_reply::send_events(conn, text, in_order);
    }
    let (hub, method, params, caller, slot_key) = (
        Arc::clone(hub),
        method.to_owned(),
        params.clone(),
        caller.map(str::to_owned),
        slot_key.clone(),
    );
    run_blocking(move || {
        handle_with_key(&hub, &method, &params, caller.as_deref(), slot_key.as_deref())
    })
    .await
}

async fn run_blocking<T: Send + 'static>(
    work: impl FnOnce() -> Result<T, RpcError> + Send + 'static,
) -> Result<T, RpcError> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(|e| RpcError::internal(format!("events read task failed: {e}")))?
}

#[cfg(test)]
pub(super) async fn dispatch(
    hub: &Arc<Hub>,
    method: &str,
    params: &Value,
    caller: Option<&str>,
) -> Result<Value, RpcError> {
    let needs_epoch = crate::hub::migration_fence::parse_ownership_epoch_param(params)?.is_some()
        || (method == method::MUX_EVENTS
            && crate::hub::migration_fence::parse_after_hash_param(params)?.is_some());
    if needs_epoch {
        let s = hub.resolve(session_key(params)?)?;
        hub.session_log(&s).await;
    }
    let slot_key = (method == method::MUX_EVENTS).then(|| page_replies::key(params));
    let _read = match &slot_key {
        Some(key) => hub.page_replies.read_slot(key).await,
        None => None,
    };
    let (hub, method, params, caller, slot_key) = (
        Arc::clone(hub),
        method.to_owned(),
        params.clone(),
        caller.map(str::to_owned),
        slot_key.clone(),
    );
    run_blocking(move || {
        handle_with_key(&hub, &method, &params, caller.as_deref(), slot_key.as_deref())
    })
    .await
}

pub(in crate::server) fn handle(
    hub: &Arc<Hub>,
    m: &str,
    params: &Value,
    caller: Option<&str>,
) -> Result<Value, RpcError> {
    handle_with_key(hub, m, params, caller, None)
}

fn handle_with_key(
    hub: &Arc<Hub>,
    m: &str,
    params: &Value,
    caller: Option<&str>,
    precomputed_key: Option<&str>,
) -> Result<Value, RpcError> {
    let incoming_epoch = crate::hub::migration_fence::parse_ownership_epoch_param(params)?;
    let s = hub.resolve(session_key(params)?)?;
    if let Some(incoming_epoch) = incoming_epoch {
        hub.validate_session_ownership_epoch(&s, incoming_epoch)
            .map_err(crate::hub::migration_fence::EpochFenceError::into_rpc_error)?;
    }
    if m == method::MUX_ATTACHMENT {
        let id =
            str_param(params, "id").ok_or_else(|| RpcError::invalid_params("id is required"))?;
        // An image a surface's unsent draft holds (`hub/composers.rs`), or one a prompt sent.
        if let Some(image) = hub.composer_image(&s, id) {
            return Ok(image);
        }
        return hub.prompt_image(&s.id, id);
    }
    if let Some(after_hash) = crate::hub::migration_fence::parse_after_hash_param(params)? {
        return handle_delta_events(hub, &s, params, after_hash);
    }
    let text = handle_events_serialized(hub, &s, params, caller, precomputed_key)?;
    serde_json::from_str(&text).map_err(|e| RpcError::internal(format!("parse events reply: {e}")))
}

pub(super) fn handle_serialized(
    hub: &Arc<Hub>,
    params: &Value,
    caller: Option<&str>,
    precomputed_key: Option<&str>,
) -> Result<Arc<String>, RpcError> {
    let incoming_epoch = crate::hub::migration_fence::parse_ownership_epoch_param(params)?;
    let s = hub.resolve(session_key(params)?)?;
    if let Some(incoming_epoch) = incoming_epoch {
        hub.validate_session_ownership_epoch(&s, incoming_epoch)
            .map_err(crate::hub::migration_fence::EpochFenceError::into_rpc_error)?;
    }
    handle_events_serialized(hub, &s, params, caller, precomputed_key)
}

fn handle_events_serialized(
    hub: &Arc<Hub>,
    s: &Arc<crate::hub::Session>,
    params: &Value,
    caller: Option<&str>,
    precomputed_key: Option<&str>,
) -> Result<Arc<String>, RpcError> {
    let pattern = str_param(params, "match");
    crate::hub::validate_match(pattern)?;
    let since_seen = params.get("sinceSeen").and_then(Value::as_bool).unwrap_or(false);
    let explicit_after = params.get("afterSeq").and_then(Value::as_u64);
    let before = params.get("beforeSeq").and_then(Value::as_u64);
    let prompt_index = params.get("promptIndex").and_then(Value::as_bool) == Some(true);
    let turn_opener = params.get("turnOpener").and_then(Value::as_bool) == Some(true);
    if since_seen && (explicit_after.is_some() || before.is_some() || prompt_index || turn_opener) {
        return Err(RpcError::invalid_params(
            "sinceSeen cannot be combined with afterSeq, beforeSeq, promptIndex, or turnOpener",
        ));
    }
    // A window of the newest turns (`turns`), and the window before one (`cursor`).
    let turns = params.get("turns").and_then(Value::as_u64);
    let cursor = match params.get("cursor") {
        None | Some(Value::Null) => None,
        Some(v) => Some(window_cursor(v)?),
    };
    if cursor.is_some() && turns.is_none() {
        return Err(RpcError::invalid_params("cursor needs turns"));
    }
    if turns.is_some()
        && (since_seen || explicit_after.is_some() || before.is_some() || prompt_index)
    {
        return Err(RpcError::invalid_params(
            "turns cannot be combined with sinceSeen, afterSeq, beforeSeq, or promptIndex",
        ));
    }
    let mut after = explicit_after.unwrap_or(0);
    let limit = params.get("limit").and_then(Value::as_u64).unwrap_or(5000) as usize;
    let max_bytes = Some(crate::hub::page_bytes(params));
    // A client that bounds its page wants the transcript in it, not superseded tool output.
    let filter = crate::hub::EventFilter::parse(params.get("kinds"))?
        .omitting_superseded(params.get("maxBytes").is_some_and(|b| !b.is_null()))
        // One subagent's own records, for its pane (`EventFilter::of_subagent`).
        .of_subagent(str_param(params, "subagent"))
        // Records past it go as stubs: a reader that pages on its own (a durable watch) always
        // moves past a record too large for its read (`EventFilter::stubbing_over`).
        .stubbing_over(
            params
                .get("recordMaxBytes")
                .and_then(Value::as_u64)
                .map(|b| usize::try_from(b).unwrap_or(usize::MAX)),
        )
        // A watch's `match`: a stubbed reply chunk says whether its whole text held it.
        .matching(pattern)
        // The phone's pages: a tool call past it goes with its output cut, marked with the
        // record's size and seq, and is read whole on the person's tap (`hub/tool_output_cut.rs`).
        .cutting_tool_output(tool_output_max(params))
        // The phone's pages: a streamed reply's chunks go joined (`hub/chunk_join.rs`).
        .joining_chunks(joins_chunks(params))
        // The phone's history: the page without what no reader draws (`hub/lean.rs`).
        .leaning(leans(params));
    let lean = filter.is_lean();
    // After a hard stop the log runs ahead of the saved session until the chat's log loads: a
    // client reading the records it missed (its own cursor, a lag's resync) asks past the saved
    // `lastSeq`, and was refused as `cursor_future`, so its hole stayed.
    hub.catch_up_tail(s);
    let seen_seq = if since_seen {
        let author = crate::author::author(params)?;
        let reader = crate::hub::reader_of(author.as_ref());
        hub.read_through(s, reader)
            .map(|seq| hub.presence.active_cutover(&s.id, reader).unwrap_or(seq))
    } else {
        None
    };
    // Read the upper bound after the cursor: a concurrent seen update can include new records.
    let (last, created) = s.read_meta(|meta| (meta.last_seq, meta.created_at));
    if since_seen {
        // A chat with no saved cursor has never been focused. It must not turn a recap
        // request into an all-history read from seq 0.
        let Some(seen) = seen_seq else {
            return serialize_reply(&EmptySeenReply {
                last_seq: last,
                events: [],
                has_more: false,
                page_through: 0,
                created_at: created,
                seen_seq: None,
            });
        };
        after = seen;
    }
    if after > last {
        return Err(RpcError::invalid_params(format!(
            "cursor_future: afterSeq {after} is beyond the last event {last}"
        )));
    }
    // A backwards read whose exclusive upper bound is already sealed (`<= last`, not a
    // `promptIndex` which scans forward for replies/withdrawn steers) depends only on records
    // strictly before that bound, so tail appends cannot change its contents while `log_stamp`
    // stays unchanged.
    let sealed_historical = !prompt_index && before.or(cursor).is_some_and(|bound| bound <= last);
    // The same ask of an unchanged log is answered directly from its pre-serialized JSON
    // (`hub/page_replies.rs`) with zero Value cloning or re-serialization.
    let kept = (!since_seen && max_bytes.is_some_and(|b| b <= page_replies::MAX_PAGE_BYTES))
        .then(|| hub.page_log_stamp(&s.id))
        .flatten()
        .map(|stamp| {
            let key = precomputed_key.map_or_else(|| page_replies::key(params), str::to_owned);
            (key, stamp)
        });
    if let Some((key, stamp)) = &kept
        && let Some(cached) = hub.page_replies.get_serialized(&s.id, key, last, *stamp)
    {
        if !prompt_index {
            hub.lane_report_cached_page_read(caller, &s.id, &cached.lane_turns);
        }
        return Ok(cached.json);
    }
    // The prompt index (`Hub::prompt_index`): the newest prompts before `beforeSeq`, cut short,
    // in a page `limit` and `maxBytes` bound, so the rail draws a long chat's every turn before
    // its history pages in, and asks for the older pages by `hasMore`.
    if prompt_index {
        let include_replies = params.get("includeReplies").and_then(Value::as_bool).unwrap_or(true);
        let mut page = hub
            .prompt_index_with_options(&s.id, before, limit, max_bytes, include_replies)
            .map_err(|e| RpcError::internal(e.to_string()))?;
        let through = newest_seq(&page.events);
        let keep = kept.filter(|(_, stamp)| {
            s.read_meta(|m| m.last_seq) == last && hub.page_log_stamp(&s.id) == Some(*stamp)
        });
        let wire = prepare_wire(&s.id, &mut page.events, false);
        let json = serialize_reply(&PromptIndexReply {
            last_seq: last,
            events: &wire,
            has_more: page.has_more,
            page_through: through,
            created_at: created,
        })?;
        if let Some((key, stamp)) = keep {
            hub.page_replies.put_serialized(
                &s.id,
                key,
                last,
                stamp,
                false,
                page_replies::CachedPage { json: Arc::clone(&json), lane_turns: Arc::from([]) },
            );
        }
        return Ok(json);
    }
    if let Some(turns) = turns {
        let turns = usize::try_from(turns).unwrap_or(usize::MAX);
        let window = hub
            .turn_window(&s.id, cursor, turns, limit, max_bytes, &filter)
            .map_err(|e| RpcError::internal(e.to_string()))?;
        let mut page = window.page;
        // A window from the log's end holds to it; an older one to its own newest record.
        let through = if cursor.is_none() { last } else { newest_seq(&page.events) };
        let opener = if turn_opener { turn_opener::turn_opener(hub, &s.id, &page) } else { None };
        hub.lane_report_events_read(caller, &s.id, &page.events);
        let keep = kept.filter(|(_, stamp)| {
            page_replies::keepable(&page.events)
                && (sealed_historical || s.read_meta(|m| m.last_seq) == last)
                && hub.page_log_stamp(&s.id) == Some(*stamp)
        });
        let lane_turns =
            if keep.is_some() { Hub::lane_report_turn_spans(&page.events) } else { Arc::from([]) };
        let wire = prepare_wire(&s.id, &mut page.events, lean);
        let json = serialize_reply(&TurnWindowReply {
            last_seq: last,
            events: &wire,
            has_more: page.has_more,
            page_through: through,
            created_at: created,
            turns: window.turns,
            cursor: window.before.map(window_cursor_text),
            turn_opener: turn_opener.then_some(opener),
            lean: lean.then_some(true),
        })?;
        if let Some((key, stamp)) = keep {
            hub.page_replies.put_serialized(
                &s.id,
                key,
                last,
                stamp,
                sealed_historical,
                page_replies::CachedPage { json: Arc::clone(&json), lane_turns },
            );
        }
        return Ok(json);
    }
    // beforeSeq pages backwards: the newest `limit` records before it.
    let read_started = std::time::Instant::now();
    let mut page = hub
        .events_page(&s.id, after, before, limit, max_bytes, before.is_some(), &filter)
        .map_err(|e| RpcError::internal(e.to_string()))?;
    // A subagent pane's open is these reads (Leo, 2026-11-27: "these take way too long to load"):
    // each says how long it took and what it sent, so a slow open names its page.
    if let Some(subagent) = str_param(params, "subagent") {
        tracing::info!(
            session = %s.id,
            subagent,
            newest = before.is_some(),
            after,
            ms = read_started.elapsed().as_secs_f64() * 1000.0,
            events = page.events.len(),
            has_more = page.has_more,
            last_seq = last,
            "subagent page read"
        );
    }
    // Read before the page: a peer's copy of the chat covers this far (`hub/peer_snapshot.rs`). A
    // page that stops short of the log (older records, or one more page to read) holds only to its
    // own last record.
    let through = if reads_to_end(true, before, last, page.has_more) {
        last
    } else {
        newest_seq(&page.events)
    };
    // Background peer read-ahead needs the same prompt context as attach. Opt in so
    // ordinary history/index reads keep their current cost (and cannot recurse here).
    let opener = if turn_opener { turn_opener::turn_opener(hub, &s.id, &page) } else { None };
    hub.lane_report_events_read(caller, &s.id, &page.events);
    // Kept when the log neither changed nor (for non-sealed tail reads) grew while reading.
    let log_stamp = hub.page_log_stamp(&s.id);
    let keep = kept.filter(|(_, stamp)| {
        page_replies::keepable(&page.events)
            && (sealed_historical || s.read_meta(|m| m.last_seq) == last)
            && log_stamp == Some(*stamp)
    });
    let lane_turns =
        if keep.is_some() { Hub::lane_report_turn_spans(&page.events) } else { Arc::from([]) };
    let wire = prepare_wire(&s.id, &mut page.events, lean);
    let json = serialize_reply(&EventsPageReply {
        last_seq: last,
        events: &wire,
        has_more: page.has_more,
        page_through: through,
        created_at: created,
        log_stamp,
        seen_seq,
        lean: lean.then_some(true),
        turn_opener: turn_opener.then_some(opener),
    })?;
    if let Some((key, stamp)) = keep {
        hub.page_replies.put_serialized(
            &s.id,
            key,
            last,
            stamp,
            sealed_historical,
            page_replies::CachedPage { json: Arc::clone(&json), lane_turns },
        );
    }
    Ok(json)
}

/// A window's `cursor` as the reply carries it: opaque to a client, which only sends it back.
pub(super) fn window_cursor_text(before: u64) -> String {
    format!("w1.{before}")
}

/// The seq a window `cursor` names: the next window holds the turns before it.
pub(super) fn window_cursor(v: &Value) -> Result<u64, RpcError> {
    v.as_str()
        .and_then(|s| s.strip_prefix("w1."))
        .and_then(|s| s.parse::<u64>().ok())
        .filter(|seq| *seq > 0)
        .ok_or_else(|| RpcError::invalid_params("cursor is not one a window reply gave"))
}

/// `joinChunks`: a newest-first page joins each run of a streamed reply's chunks into one record.
pub(super) fn joins_chunks(params: &Value) -> bool {
    params.get("joinChunks").and_then(Value::as_bool) == Some(true)
}

/// `lean`: a page without what no reader draws (`hub/lean.rs`).
pub(super) fn leans(params: &Value) -> bool {
    params.get("lean").and_then(Value::as_bool) == Some(true)
}

/// `toolOutputMaxBytes`: the most bytes a tool call record goes whole with (none: every one).
pub(super) fn tool_output_max(params: &Value) -> Option<usize> {
    params
        .get("toolOutputMaxBytes")
        .and_then(Value::as_u64)
        .map(|b| usize::try_from(b).unwrap_or(usize::MAX))
}

/// Whether a page holds to the log's end (`pageThrough` = `lastSeq`): a newest-first page asked
/// with no `beforeSeq`, or with one past the log's last record (the app's tail-first sentinel),
/// reads the log's tail, so the records after its newest are of kinds it did not ask for. A forward
/// page (`afterSeq`, no `beforeSeq`) reads to the end only when nothing is left to read. Before
/// this, a sentinel `beforeSeq` stopped `pageThrough` one record short of `lastSeq` whenever the log
/// ended in a record of an unasked kind, and the phone read again to confirm it was current.
pub(super) fn reads_to_end(forward: bool, before: Option<u64>, last: u64, has_more: bool) -> bool {
    match before {
        Some(before) => before > last,
        None => !forward || !has_more,
    }
}

/// The newest seq a page holds (0: none).
pub(super) fn newest_seq(records: &[crate::store::EventRecord]) -> u64 {
    records.iter().map(|r| r.seq).max().unwrap_or(0)
}

/// A page's records as `_acpmux/event` values, each moved into its value: the page is never
/// held twice.
pub(super) fn values(session_id: &str, records: Vec<crate::store::EventRecord>) -> Vec<Value> {
    records.into_iter().map(|r| into_event_value(session_id, r)).collect()
}

fn handle_delta_events(
    hub: &Arc<Hub>,
    s: &Arc<crate::hub::Session>,
    params: &Value,
    after_hash: [u8; 32],
) -> Result<Value, RpcError> {
    use crate::hub::migration_fence::{
        DeltaResult, DeltaSyncCursor, EpochFenceError, validate_delta_params,
    };
    let (after_seq, limit, max_bytes) = validate_delta_params(params)?;
    hub.catch_up_tail(s);
    let epoch = hub.session_ownership_epoch(s).map_err(EpochFenceError::into_rpc_error)?;
    let created = s.read_meta(|meta| meta.created_at);
    let cursor = DeltaSyncCursor { after_seq, after_hash };
    let page = hub
        .delta_events_page(s, &cursor, limit, max_bytes)
        .map_err(|e| RpcError::internal(format!("delta events failed: {e}")))?;
    let log_stamp = page.log_stamp;
    Ok(match page.result {
        DeltaResult::InSync { head_seq, head_hash } => json!({
            "events": [], "hasMore": false, "lastSeq": head_seq, "pageThrough": head_seq,
            "pageHash": head_hash, "createdAt": created, "logStamp": log_stamp,
            "deltaStatus": "in_sync", "headHash": head_hash, "ownershipEpoch": epoch,
        }),
        DeltaResult::Delta {
            from_seq,
            events,
            page_through,
            page_hash,
            head_seq,
            head_hash,
            has_more,
        } => json!({
            "events": values(&s.id, events), "hasMore": has_more, "fromSeq": from_seq,
            "lastSeq": head_seq, "pageThrough": page_through, "pageHash": page_hash,
            "createdAt": created, "logStamp": log_stamp, "deltaStatus": "delta",
            "headHash": head_hash, "ownershipEpoch": epoch,
        }),
        DeltaResult::ResetRequired { reason, head_seq, head_hash } => json!({
            "events": [], "hasMore": false, "lastSeq": head_seq, "pageThrough": 0,
            "createdAt": created, "logStamp": log_stamp, "deltaStatus": "reset_required",
            "resetReason": reason.as_str(), "headHash": head_hash, "ownershipEpoch": epoch,
        }),
    })
}

#[cfg(all(test, acpmux_tests_server))]
#[path = "events_tests.rs"]
mod tests;

#[cfg(all(test, acpmux_tests_server))]
#[path = "events_delta_tests.rs"]
mod delta_tests;

#[cfg(all(test, acpmux_tests_server))]
#[path = "events_lean_tests.rs"]
mod lean_tests;

#[cfg(all(test, acpmux_tests_server))]
#[path = "events_stall_tests.rs"]
mod stall_tests;

#[cfg(test)]
#[path = "events_read_bench.rs"]
mod read_bench;
