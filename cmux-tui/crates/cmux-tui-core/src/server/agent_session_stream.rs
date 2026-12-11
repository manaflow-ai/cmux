//! Attach replay and live-stream delivery, shared by every native attach caller.
use super::agent_session_link::list_gate::SessionListFilter;
use super::agent_session_link::{lane_refusal, list_source};
use super::*;
use crate::panic_free::JsonFields;
use crate::server::MuxClientRegistryExt as _;
use cmux_json::JsonSet as _;
use std::sync::atomic::AtomicU64;

#[allow(clippy::too_many_arguments)]
pub(super) fn connect_and_attach(
    mux: Arc<Mux>,
    client: u64,
    id: Option<Value>,
    socket: AcpmuxSocket,
    surface: SurfaceId,
    record_session: String,
    params: Value,
    read_only: bool,
    cloud_mobile: bool,
    author: Option<Value>,
    writer: MessageWriter,
) {
    let sessions = &mux.control_clients().agent_sessions;
    let release = |sessions: &AgentSessions| sessions.lock().reserved.remove(&(client, surface));
    let newest_first = params.get("afterSeq").is_none() || params.get("beforeSeq").is_some();
    let filtered = params.get("kinds").is_some();
    let slot: Arc<Mutex<ReaderSlot>> = Arc::default();
    let reader_mux = Arc::downgrade(&mux);
    // A phone's daemon lane attaches as the phone (`AcpmuxSocket::for_client`): every verb of the
    // attachment runs on this link.
    let open = || {
        let (reader_slot, reader_mux) = (slot.clone(), reader_mux.clone());
        AcpmuxLink::open(&socket, move |inbound| {
            let inbound = match reader_slot.lock().unwrap_or_else(|e| e.into_inner()).hold(inbound)
            {
                Ok(()) => return,
                Err(inbound) => inbound,
            };
            let attachment =
                reader_slot.lock().unwrap_or_else(|e| e.into_inner()).attachment.clone();
            let Some(attachment) = attachment else { return };
            deliver(&attachment, inbound);
            if attachment.ended.load(Ordering::Acquire)
                && let Some(mux) = reader_mux.upgrade()
            {
                mux.control_clients().agent_sessions.remove(&attachment);
            }
        })
    };
    let mut reopened = false;
    let (link, page) = loop {
        let link = match open() {
            Ok(link) => link,
            Err(error) => {
                release(sessions);
                // A phone's lane acpmux refused says so (a removed phone: `device.revoked`).
                refuse(&writer, id, lane_refusal(&error).unwrap_or(Refusal::Unavailable));
                return;
            }
        };
        match link.call("_acpmux/attach", params.clone(), CALL_TIMEOUT) {
            Ok(page) => break (link, bound_page(page, newest_first)),
            // The phone's Full access changed under the attach (on or off): acpmux attached
            // nothing and ended the lane, so once more on a lane served by the setting now.
            Err(error) if !reopened && agent_session_start::access_changed(&error) => {
                link.close();
                reopened = true;
            }
            Err(error) => {
                release(sessions);
                link.close();
                refuse(&writer, id, Refusal::of(error));
                return;
            }
        }
    };
    let overflow = closed_event(surface, "overflow");
    let opened = writer.start_stream(&overflow);
    let Ok(outbound) = opened else {
        release(sessions);
        link.close();
        return writer.refuse_stream(id, opened.err());
    };
    let resolved =
        page.pointer("/session/sessionId").and_then(Value::as_str).unwrap_or_default().to_string();
    // acpmux resolves an id, a name or a unique prefix of either: only the
    // session the record names exactly (its id or its full name) is the tab's.
    let named = page.pointer("/session/name").and_then(Value::as_str);
    if resolved != record_session && named != Some(record_session.as_str()) {
        release(sessions);
        link.close();
        refuse(&writer, id, Refusal::UnknownTab);
        return;
    }
    // A side chat (acpmux's `side` tag on the page) is the owner's alone: it is remembered, and
    // a teammate's, team member's or link guest's attach to it ends here, before any record.
    if side_known::tagged(&page) {
        sessions.sides.remember(&resolved);
        sessions.sides.remember(&record_session);
    }
    if author.is_some() && (side_known::tagged(&page) || sessions.sides.contains(&resolved)) {
        release(sessions);
        link.close();
        refuse(&writer, id, Refusal::NotTrusted);
        return;
    }
    slot.lock().unwrap_or_else(|e| e.into_inner()).session = Some(resolved.clone());
    // Session status changes (`_acpmux/session_changed`) come only to
    // watchers; the reader keeps only this session's and its descendants'.
    // The watch turns them on with a one-row page, then this machine's own
    // list names the descendants (a peer's session is never one,
    // `agent_session_children::descendants`). A whole watch answered every
    // peer's sessions too: 31 MB on a Mac that mirrors ~10,000, on each attach.
    // An acpmux without `session-list-filters-v1` ignores `localOnly` and
    // answers them all the same, so it gets the whole watch alone: the list
    // once, not twice (`list_gate`). The list never reaches the client: only
    // the descendants it names are followed from now on.
    let meta = author.as_ref().map(|author| json!({"acpmux": {"author": author}}));
    let mut watch = json!({"enabled": true});
    let mut own = json!({});
    if let Some(meta) = &meta {
        watch.set("_meta", meta.clone());
        own.set("_meta", meta.clone());
    }
    let capabilities = link.capabilities(meta.as_ref(), CALL_TIMEOUT);
    // On the v2 list (row 7c) the one-row watch is the switch, and the descendants come by
    // `page` with `family`, its hot part only (`agent_session_children::kin_ids`, the cap of
    // 256 kept; decision 301): no row but theirs is read. The list is opened first, so a daemon
    // without it gets v1's requests and no more; the watch goes on before the kin are read, so
    // a child started meanwhile is followed.
    let source = if capabilities.iter().any(|c| c == list_source::INFO_ROWS) {
        agent_session_children::kin_source(socket.path(), &link)
    } else {
        Ok(None)
    };
    let kin = source.and_then(|source| {
        let Some(mut source) = source else { return Ok(None) };
        let mut switch = watch.clone();
        switch.set("limit", json!(1));
        link.call("_acpmux/watch", switch, CALL_TIMEOUT)?;
        agent_session_children::kin_ids(&mut source, &resolved, false).map(Some)
    });
    let watched = match kin {
        Ok(Some(ids)) => Ok(ids),
        Err(error) => Err(error),
        // No v2 list: v1's list of this machine's sessions, walked here (a named fallback).
        Ok(None) => {
            let local = SessionListFilter { local_only: true, ..SessionListFilter::default() };
            let own = local.gate(own, capabilities);
            let list = if own.served() {
                watch.set("limit", json!(1));
                link.call("_acpmux/watch", watch, CALL_TIMEOUT).and_then(|_| {
                    link.call_whole_list("_acpmux/sessions", own.params, CALL_TIMEOUT)
                })
            } else {
                link.call_whole_list("_acpmux/watch", watch, CALL_TIMEOUT)
                    .map(|list| own.narrow(list))
            };
            list.map(|list| agent_session_children::descendant_ids(&resolved, &list))
        }
    };
    // A list read whole from bad pages would follow only some of the session's descendants,
    // and lose the changes of the rest; the client attaches again instead.
    if let Err(LinkError::BadList(_)) = &watched {
        release(sessions);
        link.close();
        refuse(&writer, id, Refusal::BadList);
        return;
    }
    let page = if author.is_some() { without_drafts(page) } else { page };
    let attachment = Arc::new(Attachment {
        author,
        client,
        surface,
        session: resolved,
        record_session,
        read_only: AtomicBool::new(read_only),
        cloud_mobile,
        mux: Arc::downgrade(&mux),
        link: link.clone(),
        writer: writer.clone(),
        outbound,
        calls: AtomicUsize::new(0),
        ordered_stream: !filtered && page.get("peer").is_none(),
        next_stream_seq: AtomicU64::new(
            page.get("lastSeq").and_then(Value::as_u64).map_or(0, |last| last.saturating_add(1)),
        ),
        ended: AtomicBool::new(false),
        permissions: Mutex::default(),
        prompts: Mutex::default(),
        children: Mutex::default(),
        person: !read_only && super::super::activity::is_chat_person(&mux, client),
        echo_key: NEXT_ECHO_KEY.fetch_add(1, Ordering::Relaxed),
    });
    if attachment.author.is_none()
        && let Ok(watched) = &watched
    {
        attachment.follow_children(watched);
    }
    for pending in page.pointer("/session/pending").and_then(Value::as_array).into_iter().flatten()
    {
        if let Some(permission) = pending.get("permissionId").and_then(Value::as_str) {
            attachment.note_permission(permission);
        }
    }
    // A teammate's page is the shared chat's: from this check to the reply no rebind lands
    // (AgentSessions::shared), and a rebind while acpmux answered ends it unseen.
    let shared = attachment.author.is_some().then(|| sessions.shared());
    if shared.is_some() && !attachment.tab_current() {
        drop(shared);
        release(sessions);
        link.close();
        refuse(&writer, id, Refusal::NotShared);
        return;
    }
    {
        let mut state = sessions.lock();
        state.reserved.remove(&(client, surface));
        // The connection ended while connecting: the slot is gone with it.
        if !writer.is_open() {
            drop(state);
            link.close();
            return;
        }
        state.attachments.insert((client, surface), attachment.clone());
    }
    let replied = ok(&writer, id, page);
    drop(shared);
    // A person's chat attached: a new attach whose first echo the Cloud agent times
    // (`activity::ECHO_CAPABILITY`), as a person's terminal attach is.
    if replied && attachment.person {
        mux.activity.note_chat_attach();
    }
    {
        // The held notifications go out after the reply, in order, before
        // any later one (the reader waits on this lock meanwhile).
        let mut reader = slot.lock().unwrap_or_else(|e| e.into_inner());
        for inbound in std::mem::take(&mut reader.early) {
            deliver(&attachment, inbound);
        }
        if reader.overflowed {
            attachment.end(Some("overflow"));
        }
        reader.attachment = Some(attachment.clone());
    }
    if !replied || attachment.ended.load(Ordering::Acquire) {
        sessions.remove(&attachment);
        attachment.end(None);
    }
}

/// Each attachment's key in the daemon's echo marks.
static NEXT_ECHO_KEY: AtomicU64 = AtomicU64::new(0);

/// `page` with at most [`MAX_PAGE_BYTES`] of records: a newest-first page
/// drops its oldest records, a forward page its newest; `hasMore` then says
/// more remain.
pub(crate) fn bound_page(mut page: Value, newest_first: bool) -> Value {
    let Some(events) = page.get_mut("events").and_then(Value::as_array_mut) else { return page };
    let sizes: Vec<usize> = events
        .iter()
        .map(|event| serde_json::to_string(event).map_or(0, |text| text.len()))
        .collect();
    let mut total: usize = sizes.iter().sum();
    if total <= MAX_PAGE_BYTES {
        return page;
    }
    let mut keep_from = 0;
    let mut keep_to = events.len();
    while total > MAX_PAGE_BYTES && keep_from < keep_to {
        if newest_first {
            total = total.saturating_sub(sizes.get(keep_from).copied().unwrap_or(0));
            keep_from += 1;
        } else {
            keep_to -= 1;
            total = total.saturating_sub(sizes.get(keep_to).copied().unwrap_or(0));
        }
    }
    let kept: Vec<Value> = events.drain(keep_from..keep_to).collect();
    *events = kept;
    page.insert("hasMore", json!(true));
    page
}

/// A `composer` record: someone's draft text. Kept on the owner's machine.
fn is_draft(record: &Value) -> bool {
    record.get("kind").and_then(Value::as_str) == Some("composer")
}

/// A replay page for a proxied (teammate) attachment: no `composer` records, no `presence`, and
/// the session's summary cut to [`TEAMMATE_SUMMARY`].
pub(crate) fn without_drafts(mut page: Value) -> Value {
    if let Some(object) = page.as_object_mut() {
        object.remove("presence");
    }
    if let Some(events) = page.get_mut("events").and_then(Value::as_array_mut) {
        events.retain(|record| !is_draft(record));
    }
    if let Some(session) = page.get_mut("session") {
        teammate_summary(session);
    }
    page
}

/// What a teammate sees of the shared chat's own summary: what the chat shows (its name, title,
/// status, turn, queue and asks), never where it runs or what it is linked to (folder, parent,
/// children, tags, tools, rules, policy, MCP servers, lane, peer, pull requests).
const TEAMMATE_SUMMARY: &[&str] = &[
    "sessionId",
    "name",
    "harness",
    "status",
    "createdAt",
    "updatedAt",
    "lastSeq",
    "eventCount",
    "turnCount",
    "title",
    "titleSource",
    "preview",
    "lastMessage",
    "queued",
    "queuePaused",
    "steering",
    "turn",
    "queue",
    "pending",
    "pendingPermissions",
    "currentModeId",
    "model",
    "stateSeq",
    "logsLoading",
];

/// Keeps only [`TEAMMATE_SUMMARY`] of a session summary.
pub(crate) fn teammate_summary(session: &mut Value) {
    if let Some(object) = session.as_object_mut() {
        object.retain(|key, _| TEAMMATE_SUMMARY.contains(&key.as_str()));
    }
}

/// What a teammate sees of a `session_changed`: which record changed what, and the summary cut
/// to [`TEAMMATE_SUMMARY`]; never the change's `peer` or any other field acpmux adds later.
pub(crate) fn teammate_change(change: &mut Value) {
    if let Some(object) = change.as_object_mut() {
        object.retain(|key, _| {
            matches!(key.as_str(), "sessionId" | "kind" | "recordKind" | "seq" | "session")
        });
    }
    if let Some(session) = change.get_mut("session") {
        teammate_summary(session);
    }
}

/// One notification or the close from the attachment's acpmux link.
pub(super) fn deliver(attachment: &Attachment, inbound: Inbound) {
    if attachment.ended.load(Ordering::Acquire) {
        return;
    }
    let (method, params) = match inbound {
        Inbound::Closed(reason) => return attachment.end(Some(reason)),
        Inbound::Notification(method, params) => (method, params),
    };
    let same_session = params.get("sessionId").and_then(Value::as_str) == Some(&attachment.session);
    // A teammate's stream holds the rebind lock from its tab check to its write, and stops once
    // the tab shows another chat, whatever the event (AgentSessions::shared).
    let mux = attachment.author.is_some().then(|| attachment.mux.upgrade()).flatten();
    let _shared = mux.as_ref().map(|mux| mux.control_clients().agent_sessions.shared());
    if attachment.author.is_some() && (mux.is_none() || !attachment.tab_current()) {
        return attachment.end(Some("detached"));
    }
    // A link guest's stream stops once its share or the guest ended, however that was noticed.
    if let (Some(mux), Some(author)) = (&mux, &attachment.author)
        && !mux.control_clients().agent_sessions.link_shares().guest_live(author)
    {
        return attachment.end(Some("share_ended"));
    }
    // A closed tab, or one that now shows another session, stops streaming.
    if same_session && !attachment.tab_current() {
        return attachment.end(Some("detached"));
    }
    match method.as_str() {
        // A teammate never sees anyone's unsent text (chat-multiplayer design section 5).
        "_acpmux/event" if same_session && attachment.author.is_some() && is_draft(&params) => {}
        "_acpmux/event" if same_session => {
            if params
                .get("seq")
                .and_then(Value::as_u64)
                .is_some_and(|seq| !attachment.accepts_stream_seq(seq))
            {
                attachment.end(Some("gap"));
                return;
            }
            let event = json!({"event": "agent-session-record", "surface": attachment.surface, "record": params});
            // The echo mark first: a reader who got this record (the Cloud agent's wake timing, a
            // test) then finds its mark. Marked after the send, the record could reach the
            // client before the mark was set. A send that fails ends the stream either way.
            attachment.note_streamed();
            // Never blocks: a client that does not keep up overflows its
            // stream, which ends with the `overflow` close (the stream's own
            // overflow text), and the client replays from what it holds.
            if attachment.writer.send_stream(&event, &attachment.outbound).is_err() {
                attachment.end_unsent();
            }
        }
        "_acpmux/permission_pending" if same_session => {
            if let Some(permission) = params.get("permissionId").and_then(Value::as_str) {
                attachment.note_permission(permission);
            }
            let event = json!({"event": "agent-session-permission", "surface": attachment.surface, "request": params});
            if attachment.writer.send_stream(&event, &attachment.outbound).is_err() {
                attachment.end_unsent();
            }
        }
        // The session's own changes, and its descendants' (`agent-session-children-v1`),
        // while the tab still shows the session.
        "_acpmux/session_changed"
            if same_session
                || (attachment.author.is_none() && attachment.follows_change(&params)) =>
        {
            if !same_session && !attachment.tab_current() {
                return attachment.end(Some("detached"));
            }
            let mut params = params;
            if attachment.author.is_some() {
                teammate_change(&mut params);
            }
            let event = json!({"event": "agent-session-changed", "surface": attachment.surface, "change": params});
            if attachment.writer.send_stream(&event, &attachment.outbound).is_err() {
                attachment.end_unsent();
            }
        }
        // Who is in the chat: acpmux sends the whole set on every change, to a client that asked.
        // To a teammate only when its bind asked for presence (`labs.chatMultiplayer`): the set
        // names who else has the chat open.
        "_acpmux/presence" if same_session && attachment.hears_presence() => {
            let event = json!({"event": "agent-session-presence", "surface": attachment.surface, "presence": params});
            if attachment.writer.send_stream(&event, &attachment.outbound).is_err() {
                attachment.end_unsent();
            }
        }
        // A prompt this attachment sent: to its chat, or to a side chat it opened and follows.
        "_acpmux/prompt_accepted" if same_session || attachment.follows_session(&params) => {
            let prompt = params.get("promptId").and_then(Value::as_str).unwrap_or_default();
            let slot = attachment.prompts.lock().unwrap_or_else(|e| e.into_inner()).remove(prompt);
            if let Some(slot) = slot {
                let _ = slot.try_send(Ok(params));
            }
        }
        "_acpmux/lagged" => attachment.end(Some("lagged")),
        _ => {}
    }
}

#[cfg(test)]
#[path = "agent_session_stream_draft_tests.rs"]
mod draft_tests;
