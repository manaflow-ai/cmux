//! Reading a chat's log: a page of its events (`_acpmux/events`) and an image one of its prompts
//! sent (`_acpmux/attachment`, `hub/prompt_images.rs`).

use super::*;
use crate::hub::page_replies;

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
    // Wait without occupying a blocking thread. Queued reads of the same page can use
    // the cached reply while the log stays unchanged.
    let _read = if method == method::MUX_EVENTS {
        hub.page_replies.read_slot(&page_replies::key(params)).await
    } else {
        None
    };
    crate::qos::off_worker(|| handle(hub, method, params, caller))
}

pub(in crate::server) fn handle(
    hub: &Arc<Hub>,
    m: &str,
    params: &Value,
    caller: Option<&str>,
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
    hub.catch_up_tail(&s);
    let seen_seq = if since_seen {
        let author = crate::author::author(params)?;
        let reader = crate::hub::reader_of(author.as_ref());
        hub.read_through(&s, reader)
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
            return Ok(json!({
                "events": [],
                "hasMore": false,
                "lastSeq": last,
                "pageThrough": 0,
                "createdAt": created,
                "seenSeq": Value::Null,
            }));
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
    // The same ask of an unchanged log is answered as it was (`hub/page_replies.rs`): an app
    // asks for a chat's newest page again and again while nothing is appended, and sealed
    // historical pages stay cached even while new events append at the tail.
    let kept = (!since_seen && max_bytes.is_some_and(|b| b <= page_replies::MAX_PAGE_BYTES))
        .then(|| hub.page_log_stamp(&s.id))
        .flatten()
        .map(|stamp| (page_replies::key(params), stamp));
    if let Some((key, stamp)) = &kept
        && let Some(reply) = hub.page_replies.get(&s.id, key, last, *stamp)
    {
        if !prompt_index {
            hub.lane_report_event_page_read(caller, &s.id, &reply);
        }
        return Ok(reply);
    }
    // The prompt index (`Hub::prompt_index`): the newest prompts before `beforeSeq`, cut short,
    // in a page `limit` and `maxBytes` bound, so the rail draws a long chat's every turn before
    // its history pages in, and asks for the older pages by `hasMore`. A daemon without it reads
    // `promptIndex` as nothing and answers the bounded page the pane also asks for. Kept while the
    // log is unchanged, as the other pages are: no prompt reads as live state.
    if prompt_index {
        let include_replies = params.get("includeReplies").and_then(Value::as_bool).unwrap_or(true);
        let page = hub
            .prompt_index_with_options(&s.id, before, limit, max_bytes, include_replies)
            .map_err(|e| RpcError::internal(e.to_string()))?;
        let through = newest_seq(&page.events);
        let keep = kept.filter(|(_, stamp)| {
            s.read_meta(|m| m.last_seq) == last && hub.page_log_stamp(&s.id) == Some(*stamp)
        });
        let reply = json!({
            "events": values(&s.id, page.events),
            "hasMore": page.has_more,
            "lastSeq": last,
            "pageThrough": through,
            "createdAt": created,
        });
        if let Some((key, stamp)) = keep {
            hub.page_replies.put(&s.id, key, last, stamp, reply.clone());
        }
        return Ok(reply);
    }
    if let Some(turns) = turns {
        let turns = usize::try_from(turns).unwrap_or(usize::MAX);
        let window = hub
            .turn_window(&s.id, cursor, turns, limit, max_bytes, &filter)
            .map_err(|e| RpcError::internal(e.to_string()))?;
        let page = window.page;
        // A window from the log's end holds to it; an older one to its own newest record.
        let through = if cursor.is_none() { last } else { newest_seq(&page.events) };
        let opener = if turn_opener { turn_opener::turn_opener(hub, &s.id, &page) } else { None };
        hub.lane_report_events_read(caller, &s.id, &page.events);
        let keep = kept.filter(|(_, stamp)| {
            page_replies::keepable(&page.events)
                && (sealed_historical || s.read_meta(|m| m.last_seq) == last)
                && hub.page_log_stamp(&s.id) == Some(*stamp)
        });
        let mut reply = json!({
            "events": page_values(&s.id, page.events, lean),
            "hasMore": page.has_more,
            "lastSeq": last,
            "pageThrough": through,
            "createdAt": created,
            "turns": window.turns,
            "cursor": window.before.map(window_cursor_text),
        });
        if turn_opener && let Some(object) = reply.as_object_mut() {
            object.insert("turnOpener".to_owned(), json!(opener));
        }
        if lean && let Some(object) = reply.as_object_mut() {
            object.insert("lean".to_owned(), json!(true));
        }
        if let Some((key, stamp)) = keep {
            if sealed_historical {
                hub.page_replies.put_sealed(&s.id, key, last, stamp, reply.clone());
            } else {
                hub.page_replies.put(&s.id, key, last, stamp, reply.clone());
            }
        }
        return Ok(reply);
    }
    // beforeSeq pages backwards: the newest `limit` records before it.
    let read_started = std::time::Instant::now();
    let page = hub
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
    let keep = kept.filter(|(_, stamp)| {
        page_replies::keepable(&page.events)
            && (sealed_historical || s.read_meta(|m| m.last_seq) == last)
            && hub.page_log_stamp(&s.id) == Some(*stamp)
    });
    let mut reply = json!({
        "events": page_values(&s.id, page.events, lean),
        "hasMore": page.has_more,
        "lastSeq": last,
        "pageThrough": through,
        // The session the page is of: a copy never joins another journal of the same id.
        "createdAt": created,
        // The chat's count of changes to lines already written (`Store::log_stamp`): a reader
        // that keeps pages (the phone's kept older pages) reads them again when it differs.
        // Null when the log does not read; a daemon before this field sends none.
        "logStamp": hub.page_log_stamp(&s.id),
    });
    if let Some(seen) = seen_seq {
        reply["seenSeq"] = json!(seen);
    }
    // Says the records are lean: a daemon before `lean` sends them whole and says nothing.
    if lean && let Some(object) = reply.as_object_mut() {
        object.insert("lean".to_owned(), json!(true));
    }
    if turn_opener && let Some(object) = reply.as_object_mut() {
        object.insert("turnOpener".to_owned(), json!(opener));
    }
    if let Some((key, stamp)) = keep {
        if sealed_historical {
            hub.page_replies.put_sealed(&s.id, key, last, stamp, reply.clone());
        } else {
            hub.page_replies.put(&s.id, key, last, stamp, reply.clone());
        }
    }
    Ok(reply)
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

/// A page's records: as [`values`], or lean without the `sessionId` each repeats (the page's,
/// named in its ask).
fn page_values(
    session_id: &str,
    records: Vec<crate::store::EventRecord>,
    lean: bool,
) -> Vec<Value> {
    if !lean {
        return values(session_id, records);
    }
    records
        .into_iter()
        .map(|r| {
            let mut value = into_event_value(session_id, r);
            if let Some(object) = value.as_object_mut() {
                object.remove("sessionId");
            }
            value
        })
        .collect()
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

#[cfg(test)]
#[path = "events_read_bench.rs"]
mod read_bench;
