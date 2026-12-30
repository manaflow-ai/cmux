//! Turning a hub record into the notifications one connection is sent.

use super::*;

/// The `_acpmux/event` params of a record of this daemon's own chat, built once and shared by
/// every connection (`HubEvent::event_params`). `deliver`'s `routed` leaves them as they are: it
/// changes only a peer's chat's, and `event_value` has no `peer` to take out. None for a peer's.
fn shared_event(ev: &HubEvent) -> Option<Arc<Value>> {
    if ev.remote.is_some() {
        return None;
    }
    ev.event_params
        .get_or_build_for(ev.row.fanout.owed(), || Some(event_value(&ev.session_id, &ev.record)))
}

/// Formats a remote `_acpmux/session_changed` JSON-RPC notification line directly from a
/// pre-serialized [`crate::hub::PeerRow`] JSON payload without parsing into a `Value` DOM or
/// cloning/re-serializing it.
pub(super) fn format_remote_session_changed_line(
    sid: &str,
    qualified: &str,
    session_json: &str,
    kind: &str,
    seq: u64,
    peer: &str,
    list_seq: u64,
) -> Option<String> {
    use std::io::Write as _;
    if session_json.is_empty() {
        return None;
    }
    let mut buf = Vec::with_capacity(session_json.len().saturating_add(256));
    buf.extend_from_slice(
        br#"{"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{"kind":"#,
    );
    serde_json::to_writer(&mut buf, kind).ok()?;
    write!(buf, r#","listSeq":{list_seq},"peer":"#).ok()?;
    serde_json::to_writer(&mut buf, peer).ok()?;
    buf.extend_from_slice(br#","qualifiedSessionId":"#);
    serde_json::to_writer(&mut buf, qualified).ok()?;
    buf.extend_from_slice(br#","recordKind":"#);
    serde_json::to_writer(&mut buf, kind).ok()?;
    write!(buf, r#","seq":{seq},"session":"#).ok()?;
    buf.extend_from_slice(session_json.as_bytes());
    buf.extend_from_slice(br#","sessionId":"#);
    serde_json::to_writer(&mut buf, sid).ok()?;
    buf.extend_from_slice(b"}}\n");
    String::from_utf8(buf).ok()
}

/// The pre-serialized `_acpmux/event` JSON-RPC notification line for a local record (without
/// per-connection `prev` or `chunkRef`), built once directly from `EventRecord` and shared by
/// every local raw-text connection. None when the line exceeds `MAX_MESSAGE_BYTES`.
fn shared_event_line(ev: &HubEvent) -> Option<Arc<String>> {
    ev.row.event_line.get_or_build_for(ev.row.fanout.owed(), || {
        pending::event_notification_line(&ev.session_id, &ev.record)
    })
}

/// Turn a hub record into client notifications for one connection. It is called only for the
/// records routed to the connection (`interest.rs`): a record a watcher is sent anything for here
/// must be one `interest::watch_hears` names.
pub(super) fn deliver(hub: &Hub, conn: &Conn, ev: HubEvent) {
    // The close of one peer's batch of rows (`hub/list_guard.rs` `send_remote_batch`): only a
    // watcher that asked for batches hears it, in place of the rows' `session_changed`.
    if ev.record.kind == crate::hub::PEER_ROWS_CHANGED {
        if let Some(remote) = &ev.remote
            && conn.peer_row_batches.load(Ordering::SeqCst)
            && conn.watch_all.load(Ordering::SeqCst)
            && !view::a_link(conn)
            && !conn.leaves_out_row()
        {
            let mut params = ev.record.msg.clone();
            params.set("peer", json!(remote.peer));
            params.set("listSeq", json!(ev.list_seq));
            conn.send(&Message::notification(method::MUX_PEER_ROWS_CHANGED, params));
        }
        return;
    }
    conn.controls.event(hub, conn, &ev);
    if ev.record.kind == crate::hub::PEER_LAGGED {
        if conn.sub_opts(&ev.session_id).is_some() {
            conn.send(&Message::notification("_acpmux/lagged", ev.record.msg.clone()));
        }
        return;
    }
    if ev.record.kind == crate::peer::PEER_REWOUND {
        if conn.sub_opts(&ev.session_id).is_some() {
            let mut params = ev.record.msg.clone();
            if let (Some(remote), Some(fields)) = (&ev.remote, params.as_object_mut()) {
                fields.insert("peer".to_owned(), json!(remote.peer));
            }
            conn.send(&Message::notification(method::MUX_REWOUND, params));
        }
        return;
    }
    // The key of this chat's row in the queue (`outbound::Row`): its id, qualified for a peer's.
    let row_key = || -> Arc<str> {
        match &ev.remote {
            Some(remote) => remote.qualified_id(&ev.session_id).into(),
            None => Arc::from(ev.session_id.as_str()),
        }
    };
    // A chat's cold archive came or went (`hub/cold_archive.rs`): its row's `coldArchive`; or
    // another unlogged row change (`row_notice`). Not a logged record, so nothing but this
    // notice goes out for it.
    if ev.record.dir == crate::hub::COLD_CHANGED {
        let attached = conn.sub_opts(&ev.session_id).is_some();
        if !attached && conn.leaves_out_row() {
            session_patch::forget(conn, &ev.session_id);
            return;
        }
        held_rows::flush(hub, conn);
        if (attached || conn.watch_all.load(Ordering::SeqCst))
            && let Ok(s) = hub.resolve(&ev.session_id)
        {
            let full = attached || conn.watch_tools.load(Ordering::SeqCst);
            let mut session =
                if full { hub.session_summary(&s) } else { hub.session_list_summary(&s) };
            if conn.omit_time_breakdown.load(Ordering::SeqCst)
                || (attached && omits_time_breakdown(conn, &ev.session_id))
            {
                requests::without_time_breakdown(&mut session);
            }
            let notice = json!({"sessionId": ev.session_id, "kind": ev.record.kind, "recordKind": ev.record.kind, "seq": s.read_meta(|m| m.last_seq), "listSeq": ev.list_seq});
            // A patch names the row it builds on, so it is never replaced in the queue.
            if session_patch::send_row(conn, &ev.session_id, full, attached, &session, notice) {
                return;
            }
            let msg = Message::notification(
                method::MUX_SESSION_CHANGED,
                json!({"sessionId": ev.session_id, "session": session, "kind": ev.record.kind, "recordKind": ev.record.kind, "seq": s.read_meta(|m| m.last_seq), "listSeq": ev.list_seq}),
            );
            // An attached chat's row stays among its updates; a watcher's is its latest state.
            let row =
                if attached { outbound::Row::Attached } else { outbound::Row::Latest(row_key()) };
            conn.send_row(&msg, row);
        }
        return;
    }
    chats::push_activity(hub, conn, &ev);
    processes::push_update(conn, &ev);
    let rec = &ev.record;
    // Attached peer updates retain the raw wire id, but also identify its owner and the id its
    // row has here (`qualifiedSessionId`), so clients key live transcripts and prompts by the
    // same route as their session rows. A peer daemon's link names it by its own route.
    let routed = |mut params: Value| {
        // A chat that moved to a peer keeps the shape its records had here (`follow.rs`).
        if ev.remote.is_some() && conn.follows.following(&ev.session_id) {
            return params;
        }
        if conn.origin != Origin::Peer
            && let Some(remote) = &ev.remote
        {
            races::peer::qualify_event(&remote.peer, &mut params);
            params.set("qualifiedSessionId", Value::String(remote.qualified_id(&ev.session_id)));
        }
        if let Some(obj) = params.as_object_mut() {
            obj.remove("peer");
            if let Some(remote) = &ev.remote {
                obj.insert("peer".into(), json!(remote.peer));
            }
        }
        params
    };
    let watching = conn.watch_all.load(Ordering::SeqCst);
    let sub = conn.sub_opts(&ev.session_id);
    let attached = sub.is_some();
    if !watching && !attached {
        return;
    }
    if let Some(sub) = &sub
        && rec.dir != "peer"
    {
        // A session message a `session/load` replay already sent here, as its envelope or its
        // notice, is not sent again (`MessageNotices`); an event stream hears only the kinds it
        // asked for, this notice too.
        let message = rec.dir == "mux" && rec.kind == "_acpmux/message";
        let heard = !sub.event_stream || sub.filter.matches_live(rec);
        let repeat = message && heard && {
            let owner = ev.remote.as_ref().map(|r| r.peer.as_str());
            !conn.message_notices.lock_or_recover().live(owner, &ev.session_id, rec.seq)
        };
        // Whether this record went out (or a replay sent it): a peer daemon's link hears of one
        // that did not by its seq alone (`MUX_UNSENT`).
        let mut sent = repeat || sub.event_stream;
        // The agent's stream to a client that draws nothing of the chat while hidden: left out,
        // and read again from its cursor once shown (`SubOpts::quiet_hidden`). Every other record
        // (status, turn ends, asks, the queue) still goes, so its row and its asks stay current.
        let quiet = sub.quiet_hidden
            && sub.hidden
            && rec.dir == "in"
            && rec.msg.get("method").and_then(Value::as_str) == Some(method::SESSION_UPDATE)
            && (!sub.event_stream || sub.filter.matches_live(rec))
            && conn.leaves_out_hidden(&ev.session_id, rec.seq);
        if repeat || quiet {
            // Sent by the replay, or left out while hidden (the show's `_acpmux/lagged` covers
            // those). A replayed record is the client's: the next record's `prev` counts it.
            if repeat && sub.event_stream {
                conn.stream_prev(&ev.session_id, rec.seq);
            }
        } else if sub.event_stream {
            if sub.filter.matches_live(rec) {
                // A peer daemon's link keeps its own cursors (`peer_forward.rs`); every client
                // that draws the chat hears what this stream sent before the record.
                let prev = if conn.origin != Origin::Peer {
                    conn.stream_prev(&ev.session_id, rec.seq)
                } else {
                    0
                };
                if ev.remote.is_none() && conn.origin != Origin::Peer && conn.raw_text {
                    match conn.chunk_deltas.frame_local_record(&ev.session_id, rec, prev) {
                        chunk_deltas::LocalFrame::CompactChunk(line) => {
                            conn.send_notification_line(
                                chunk_deltas::CHUNK,
                                std::borrow::Cow::Owned(line),
                            );
                        }
                        chunk_deltas::LocalFrame::ChunkTooLarge => {
                            crate::wire_size::observe(
                                crate::wire_size::What::Method(chunk_deltas::CHUNK),
                                crate::rpc::OVER_CAP,
                            );
                            conn.left_out_too_large(
                                Some(chunk_deltas::CHUNK),
                                crate::rpc::OVER_CAP,
                            );
                        }
                        chunk_deltas::LocalFrame::FullEvent { chunk_ref } => {
                            match shared_event_line(&ev) {
                                Some(base) if prev == 0 && chunk_ref.is_none() => {
                                    conn.send_notification_line(
                                        method::MUX_EVENT,
                                        std::borrow::Cow::Borrowed(&base),
                                    );
                                }
                                Some(base) => {
                                    if let Some(line) =
                                        chunk_deltas::splice_event_line(&base, prev, chunk_ref)
                                    {
                                        conn.send_notification_line(
                                            method::MUX_EVENT,
                                            std::borrow::Cow::Owned(line),
                                        );
                                    } else {
                                        let mut params = event_value(&ev.session_id, rec);
                                        if prev > 0 {
                                            params.set("prev", json!(prev));
                                        }
                                        if let Some(chunk_ref) = chunk_ref {
                                            params.set("chunkRef", json!(chunk_ref));
                                        }
                                        conn.send(&Message::notification(
                                            method::MUX_EVENT,
                                            params,
                                        ));
                                    }
                                }
                                None => {
                                    crate::wire_size::observe(
                                        crate::wire_size::What::Method(method::MUX_EVENT),
                                        crate::rpc::OVER_CAP,
                                    );
                                    conn.left_out_too_large(
                                        Some(method::MUX_EVENT),
                                        crate::rpc::OVER_CAP,
                                    );
                                }
                            }
                        }
                    }
                } else {
                    match shared_event(&ev) {
                        // A compact chunk reads the shared params in place; `prev` rides the frame.
                        Some(params) => conn.send(&conn.chunk_deltas.frame_shared(
                            &ev.session_id,
                            &params,
                            prev,
                        )),
                        None => {
                            let mut params = routed(event_value(&ev.session_id, rec));
                            if prev > 0 {
                                params.set("prev", json!(prev));
                            }
                            conn.send(&conn.chunk_deltas.frame(&ev.session_id, params));
                        }
                    }
                }
            }
        } else {
            // Agent -> client updates as standard ACP notifications.
            if rec.dir == "in"
                && !rec.kind.ends_with(".replay")
                && let Some(m) = rec.msg.get("method").and_then(Value::as_str)
                && m == method::SESSION_UPDATE
            {
                let message = || {
                    hub.session_update_encodes.fetch_add(1, Ordering::Relaxed);
                    let mut params = rec.msg.get("params").cloned().unwrap_or(json!({}));
                    params.set("sessionId", Value::String(ev.session_id.as_str().to_owned()));
                    crate::hub::merge_mux_meta(
                        &mut params,
                        json!({"seq": rec.seq, "at": rec.at, "kind": rec.kind}),
                    );
                    Message::notification(method::SESSION_UPDATE, routed(params))
                };
                if conn.origin == Origin::Peer {
                    // A peer daemon's link redacts and masks per connection (`send_replying`).
                    conn.send(&message());
                } else {
                    // Every other connection reads the line as it is: built once per record,
                    // shared (`HubEvent::update_line`). None: too large for one frame.
                    // Held while this connection sends it ([`crate::hub::Shared`]).
                    // Kept for the connections still owed it ([`crate::hub::Shared`]).
                    let line = ev.update_line.get_or_build_for(ev.row.fanout.owed(), || {
                        message().bounded_line_replying(None).ok()
                    });
                    match line {
                        Some(line) => conn.send_line(&line),
                        None => conn.send(&message()),
                    }
                }
                sent = true;
            }
            if rec.dir == "mux" {
                if ev.remote.is_none() && conn.origin != Origin::Peer && conn.raw_text {
                    match shared_event_line(&ev) {
                        Some(line) => conn.send_notification_line(
                            method::MUX_EVENT,
                            std::borrow::Cow::Borrowed(&line),
                        ),
                        None => {
                            crate::wire_size::observe(
                                crate::wire_size::What::Method(method::MUX_EVENT),
                                crate::rpc::OVER_CAP,
                            );
                            conn.left_out_too_large(Some(method::MUX_EVENT), crate::rpc::OVER_CAP);
                        }
                    }
                } else {
                    let params = match shared_event(&ev) {
                        Some(params) => Value::clone(&params),
                        None => routed(event_value(&ev.session_id, rec)),
                    };
                    conn.send(&Message::notification(method::MUX_EVENT, params));
                }
                sent = true;
            }
        }
        // The owner's copy of this chat takes a live record only next to what it covers
        // (`hub/peer_snapshot.rs` `take_record`): without this, the turn's own `session/prompt`
        // stopped it until the next page, so a move during a long turn found a copy without
        // the running turn or the prompts queued behind it.
        if !sent
            && rec.seq > 0
            && conn.origin == Origin::Peer
            && ev.remote.is_none()
            && conn.client_features.hears_any(&[client_features::UNSENT_FEATURE])
        {
            conn.send(&Message::notification(
                method::MUX_UNSENT,
                json!({"sessionId": ev.session_id, "seq": rec.seq}),
            ));
        }
        if message
            && heard
            && !repeat
            && conn.client_features.hears_any(&[crate::capabilities::SESSION_MESSAGES])
        {
            // Routed as the event beside it: a peer's chat id alone may match one here.
            conn.send(&Message::notification(method::MUX_MESSAGE, routed(rec.msg.clone())));
        }
        if rec.dir == "mux" && is_permission_ask(&rec.kind) {
            conn.send(&Message::notification(
                method::MUX_PERMISSION_PENDING,
                routed(permission_pending(&ev.session_id, rec, "attach", ev.remote.is_none())),
            ));
        }
        if let Some(following) = &sub.rows
            && !quiet
            && ev.remote.is_none()
            && let Some((notice, params)) = crate::rows::live(hub, &ev.session_id, rec, following)
        {
            conn.send(&Message::notification(notice, params));
        }
    }
    if watching {
        if let Some(remote) = &ev.remote {
            // A peer's prompt the person must answer, for a unix socket or app
            // watcher that did not attach the session (`hub/person.rs` (c)):
            // never relayed on to a Web client or another peer daemon.
            if rec.kind == crate::hub::PEER_PERMISSION_PENDING {
                if !attached && !conn.origin.web_class() {
                    conn.send_row(
                        &Message::notification(
                            method::MUX_PERMISSION_PENDING,
                            peer_permission_pending(&ev.session_id, rec, remote),
                        ),
                        outbound::Row::After(row_key()),
                    );
                }
                return;
            }
            // Peers already filter to the interesting kinds and send a summary. Another
            // daemon's link hears no change of a row this daemon mirrors: the link drops every
            // such row (`peer.rs` `watch_sessions`), so each change of one peer's row went out on
            // every other peer's link for nothing (24 copies of every change with one daemon's
            // 25 peers, 2026-10-30), and the row's origin hears it from its own. A row of a batch
            // reaches a watcher that asked for batches as the batch's one notice, unless this
            // connection attached the row's chat (`send_remote_batch`, `peer_rows_changed`).
            let batched =
                ev.peer_batch && !attached && conn.peer_row_batches.load(Ordering::SeqCst);
            if rec.dir == "peer" && !view::a_link(conn) && !batched {
                held_rows::flush(hub, conn);
                let sid = remote.summary.session_id().unwrap_or(&ev.session_id);
                // The packed row, parsed once per record for every connection that sends it
                // (`EventRow::peers`) and kept until the last takes the event (`SharedRow`).
                let tools = attached || conn.watch_tools.load(Ordering::SeqCst);
                let qualified = remote.qualified_id(&ev.session_id);
                if !attached && conn.leaves_out_row() {
                    // Read again with the list once a chat here shows (`leaves_out_row`).
                    session_patch::forget(conn, &qualified);
                    return;
                }
                // A hub machine's row is not in this connection's list when it could open none
                // (`mesh_read.rs` `list_reach`): neither is its change.
                if !attached
                    && !super::mesh_relay::read::list_reach(conn).hub
                    && hub.mesh_book_has_host(&remote.peer)
                {
                    return;
                }
                // A purge names the row that went, nothing more, as this daemon's own purges do
                // (below): the whole row went to every watcher with each one, about 4.6 KB, 600 a
                // minute on a Mac linked to 124 machines (2026-11-30), and every client reads only
                // its id. The row's id, its qualified id and its peer: what a client keys it by.
                if rec.kind == "purged" {
                    session_patch::forget(conn, &qualified);
                    let session = json!({"sessionId": sid, "qualifiedSessionId": qualified, "peer": remote.peer});
                    let row = if attached {
                        outbound::Row::Attached
                    } else {
                        outbound::Row::Latest(row_key())
                    };
                    conn.send_row(
                        &Message::notification(
                            method::MUX_SESSION_CHANGED,
                            json!({"sessionId": sid, "qualifiedSessionId": qualified, "session": session, "kind": rec.kind, "recordKind": rec.kind, "seq": rec.seq, "peer": remote.peer, "listSeq": ev.list_seq}),
                        ),
                        row,
                    );
                    return;
                }
                let lean = conn.omit_time_breakdown.load(Ordering::SeqCst);
                let row = if attached {
                    outbound::Row::Attached
                } else {
                    outbound::Row::Latest(row_key())
                };
                if !conn.session_delta.load(Ordering::SeqCst)
                    && conn.raw_text
                    && conn.origin != Origin::Peer
                {
                    let session_json = remote.summary.changed_text_with_options(tools, !lean);
                    if let Some(line) = format_remote_session_changed_line(
                        sid,
                        &qualified,
                        &session_json,
                        &rec.kind,
                        rec.seq,
                        &remote.peer,
                        ev.list_seq,
                    ) {
                        conn.send_row_line(method::MUX_SESSION_CHANGED, line, row);
                        return;
                    }
                }
                let peer_cell = ev.row.peer_cell(tools, lean);
                let session = peer_cell
                    .get_or_build_for(ev.row.fanout.owed(), || {
                        let mut session: Value = serde_json::from_str(
                            &remote.summary.changed_text_with_options(tools, !lean),
                        )
                        .unwrap_or(Value::Null);
                        if lean {
                            requests::without_time_breakdown(&mut session);
                        }
                        Some(session)
                    })
                    .unwrap_or_default();
                if session.is_object() {
                    let notice = json!({"sessionId": sid, "qualifiedSessionId": qualified, "kind": rec.kind, "recordKind": rec.kind, "seq": rec.seq, "peer": remote.peer, "listSeq": ev.list_seq});
                    if session_patch::send_row_with_shape(
                        conn,
                        &qualified,
                        tools,
                        attached,
                        &session,
                        || peer_cell.shape_for(&session),
                        notice,
                    ) {
                        return;
                    }
                }
                conn.send_row(
                    &Message::notification(
                        method::MUX_SESSION_CHANGED,
                        json!({"sessionId": sid, "qualifiedSessionId": qualified, "session": session, "kind": rec.kind, "recordKind": rec.kind, "seq": rec.seq, "peer": remote.peer, "listSeq": ev.list_seq}),
                    ),
                    row,
                );
            }
            return;
        }
        if rec.dir == "mux" && rec.kind == "purged" {
            held_rows::flush(hub, conn);
            session_patch::forget(conn, &ev.session_id);
            if !attached && conn.leaves_out_row() {
                return;
            }
            // `replaced`: the same chat came back under this id (`Session::replaced`).
            let mut params = json!({"sessionId": ev.session_id, "session": {"sessionId": ev.session_id}, "kind": "purged", "recordKind": "purged", "seq": rec.seq, "listSeq": ev.list_seq});
            if rec.msg.get("replaced") == Some(&Value::Bool(true)) {
                params.set("replaced", Value::Bool(true));
            }
            // A purge is not passed by a newer row (a `replaced` chat starts over after it).
            conn.send_row(
                &Message::notification(method::MUX_SESSION_CHANGED, params),
                outbound::Row::After(row_key()),
            );
            return;
        }
        // A deferred new chat has no attachment yet. Its command publication must still wake
        // the page's read of that chat's command list, including when skills arrive after creation.
        if rec.dir != "mux" && rec.kind != "available_commands_update" {
            return;
        }
        let Some(kind) = change_kind::session_change_kind(&rec.kind) else { return };
        // A chat's command list still wakes its read (above); its asks still go (below).
        let row_left_out =
            !attached && rec.kind != "available_commands_update" && conn.leaves_out_row();
        // A watcher that is not attached still learns a permission is waiting, after the row
        // that recorded it.
        let ask_pending = || {
            if is_permission_ask(&rec.kind) && !attached {
                conn.send_row(
                    &Message::notification(
                        method::MUX_PERMISSION_PENDING,
                        permission_pending(&ev.session_id, rec, "watch", ev.remote.is_none()),
                    ),
                    outbound::Row::After(row_key()),
                );
            }
        };
        if row_left_out {
            session_patch::forget(conn, &ev.session_id);
            ask_pending();
            return;
        }
        // The row of a record that opens a turn waits behind the turn's first output
        // (`held_rows.rs`); any other row goes after the ones held, in row order.
        if attached && held_rows::opens_a_turn(&rec.kind) {
            conn.held_rows.hold(&ev.session_id, &rec.kind, rec.seq, ev.list_seq);
            return;
        }
        let _held_row = held_rows::flush_sharing(hub, conn, Some(&ev));
        // Built once per record, by the first watcher that sends it, and shared by the others
        // (`HubEvent::row`): with many watchers, each built the whole row again.
        let full = attached || conn.watch_tools.load(Ordering::SeqCst);
        // A full row is mostly its time breakdown (93 of 96 KB on a 2,000-turn chat), sent again
        // on every record of a running turn; a client that draws none shares a row without it.
        let lean = full
            && (conn.omit_time_breakdown.load(Ordering::SeqCst)
                || (attached && omits_time_breakdown(conn, &ev.session_id)));
        let [list_row, full_row, lean_row] = &ev.row.cells;
        let row = if lean {
            lean_row
        } else if full {
            full_row
        } else {
            list_row
        };
        let summary = row.get_or_build_for(ev.row.fanout.owed(), || {
            let s = hub.resolve(&ev.session_id).ok()?;
            hub.watcher_row_builds.fetch_add(1, Ordering::Relaxed);
            Some(if full {
                let mut summary = hub.session_change_summary(&s, rec.seq);
                if lean {
                    requests::without_time_breakdown(&mut summary);
                }
                summary
            } else {
                hub.session_list_summary(&s)
            })
        });
        if let Some(summary) = summary {
            let notice = json!({"sessionId": ev.session_id, "kind": kind, "recordKind": rec.kind, "seq": rec.seq, "listSeq": ev.list_seq});
            if !session_patch::send_row_with_shape(
                conn,
                &ev.session_id,
                full,
                attached,
                &summary,
                || row.shape_for(&summary),
                notice,
            ) {
                let row = if attached {
                    outbound::Row::Attached
                } else {
                    outbound::Row::Latest(row_key())
                };
                conn.send_row(
                    &Message::notification(
                        method::MUX_SESSION_CHANGED,
                        held_rows::row_notice(
                            &ev.session_id,
                            &summary,
                            kind,
                            &rec.kind,
                            rec.seq,
                            ev.list_seq,
                        ),
                    ),
                    row,
                );
            }
        }
        ask_pending();
    }
}

#[cfg(test)]
#[path = "remote_purge_row_tests.rs"]
mod remote_purge_row_tests;
