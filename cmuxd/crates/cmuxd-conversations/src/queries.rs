//! Read models for `cmuxd-conversations`: threads, link resolution, search, and `home-inbox`.

use crate::store::ConversationStoreInner;
use crate::types::{
    ConversationError, HOME_INBOX_IDS_MAX, HOME_INBOX_WINDOW_MAX, HomeInboxParams, InboxState,
    ResolvedLink, StoredConversation, ThreadPage, ThreadSummary,
};
use cmux_conversation::{
    HomeChangeLog, HomeDelta, HomeHead, HomeInboxInput, HomeListState, HomeOrder, HomeRow,
    HomeScope, HomeWindow, Message, PreviewWords, Reject, SearchHit, SearchInput, SearchSource,
    Summary, ThreadStatus, home_inbox, merge_rows, parse_link, search_conversations, summary,
};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};

const MAX_LINK_PATH: usize = 64;

/// Compute `ThreadSummary` entries for every root message present in `page_messages` that has
/// replies or an attached thread object.
pub fn thread_summaries(
    conv: &StoredConversation,
    page_messages: &[Message],
) -> Vec<ThreadSummary> {
    let mut out = Vec::new();
    for root in page_messages {
        if root.thread_root.is_some() {
            continue;
        }
        let summary_opt = build_thread_summary(conv, root, false);
        if let Some(ts) = summary_opt {
            out.push(ts);
        }
    }
    out
}

/// Build one `ThreadPage` for `conversation-thread`.
pub fn thread_page(
    store: &ConversationStoreInner,
    conv_id: &str,
    root_id: &str,
    after_seq: u64,
    limit: u32,
) -> Result<ThreadPage, ConversationError> {
    let conv = store
        .data
        .conversations
        .get(conv_id)
        .ok_or(ConversationError::Rejected(Reject::UnknownConversation))?;
    let root = conv
        .messages
        .iter()
        .find(|m| m.id == root_id)
        .cloned()
        .ok_or(ConversationError::Rejected(Reject::UnknownMessage))?;
    if root.thread_root.is_some() {
        return Err(ConversationError::Rejected(Reject::InvalidThreadRoot));
    }
    let mut replies: Vec<Message> = conv
        .messages
        .iter()
        .filter(|m| m.thread_root.as_deref() == Some(root_id) && m.seq > after_seq)
        .cloned()
        .collect();
    let take = limit as usize;
    let has_more = replies.len() > take;
    if has_more {
        replies.truncate(take);
    }
    let thread = build_thread_summary(conv, &root, true).unwrap_or(ThreadSummary {
        root: root.id.clone(),
        reply_count: 0,
        last_reply_seq: None,
        last_reply_at: None,
        authors: Vec::new(),
        status: ThreadStatus::Open,
        title: None,
        owner: None,
        resolved_by: None,
        resolved_at: None,
    });
    Ok(ThreadPage {
        root,
        replies,
        has_more,
        thread,
    })
}

fn build_thread_summary(
    conv: &StoredConversation,
    root: &Message,
    always_include: bool,
) -> Option<ThreadSummary> {
    let mut reply_count = 0u64;
    let mut last_reply_seq: Option<u64> = None;
    let mut last_reply_at: Option<String> = None;
    let mut authors: Vec<String> = Vec::new();
    for m in &conv.messages {
        if m.thread_root.as_deref() != Some(root.id.as_str()) {
            continue;
        }
        if m.retracted_at.is_some() {
            continue;
        }
        reply_count += 1;
        last_reply_seq = Some(m.seq);
        last_reply_at = Some(m.created_at.clone());
        if authors.len() < 3 && !authors.iter().any(|a| a == &m.author) {
            authors.push(m.author.clone());
        }
    }
    let has_obj = root.thread.as_ref().is_some_and(|t| !t.is_empty());
    if !always_include && reply_count == 0 && !has_obj {
        return None;
    }
    let (status, title, owner, resolved_by, resolved_at) = match &root.thread {
        Some(t) => {
            let status = t.status(last_reply_seq);
            let (rb, ra) = if status == ThreadStatus::Resolved {
                t.resolved
                    .as_ref()
                    .map(|r| (Some(r.by.clone()), Some(r.at.clone())))
                    .unwrap_or((None, None))
            } else {
                (None, None)
            };
            (status, t.title.clone(), t.owner.clone(), rb, ra)
        }
        None => (ThreadStatus::Open, None, None, None, None),
    };
    Some(ThreadSummary {
        root: root.id.clone(),
        reply_count,
        last_reply_seq,
        last_reply_at,
        authors,
        status,
        title,
        owner,
        resolved_by,
        resolved_at,
    })
}

/// Resolve a `cmux://conversation/<id>[/message/<id>]` permalink (`conversation-link-resolve`).
pub fn resolve_link(
    store: &ConversationStoreInner,
    url: &str,
) -> Result<ResolvedLink, ConversationError> {
    let link = parse_link(url).ok_or_else(|| {
        ConversationError::BadRequest(
            "bad request: url is not a cmux conversation or message link".into(),
        )
    })?;
    let conv = store
        .data
        .conversations
        .get(&link.conversation)
        .ok_or(ConversationError::Rejected(Reject::UnknownConversation))?;
    let sum = summary(&conv.head, conv.messages.last());
    let Some(msg_id) = link.message else {
        return Ok(ResolvedLink {
            url: url.to_string(),
            conversation: sum,
            message: None,
            thread_root: None,
            path: Vec::new(),
            truncated: None,
        });
    };
    let msg = conv
        .messages
        .iter()
        .find(|m| m.id == msg_id)
        .cloned()
        .ok_or(ConversationError::Rejected(Reject::UnknownMessage))?;
    let mut path = Vec::new();
    let mut cur = msg.reply_to.as_ref().map(|r| r.message_id.clone());
    let mut visited = HashSet::new();
    visited.insert(msg.id.clone());
    let mut truncated = false;
    while let Some(parent_id) = cur {
        if path.len() >= MAX_LINK_PATH {
            truncated = true;
            break;
        }
        if !visited.insert(parent_id.clone()) {
            break;
        }
        path.push(parent_id.clone());
        cur = conv
            .messages
            .iter()
            .find(|m| m.id == parent_id)
            .and_then(|m| m.reply_to.as_ref().map(|r| r.message_id.clone()));
    }
    path.reverse();
    Ok(ResolvedLink {
        url: url.to_string(),
        conversation: sum,
        thread_root: msg.thread_root.clone(),
        message: Some(msg),
        path,
        truncated: truncated.then_some(true),
    })
}

/// Search across conversations where `actor` is a participant (`conversation-search`).
pub fn search_store(
    store: &ConversationStoreInner,
    actor: &str,
    query: String,
    limit: u32,
) -> Result<Vec<SearchHit>, ConversationError> {
    let sources: Vec<SearchSource> = store
        .data
        .conversations
        .values()
        .filter(|c| c.head.participant(actor).is_some())
        .map(|c| SearchSource {
            head: c.head.clone(),
            messages: c.messages.clone(),
        })
        .collect();
    let input = SearchInput { query, limit };
    search_conversations(actor, &input, &sources).map_err(ConversationError::SearchRejected)
}

/// Compute a `home-inbox` reply (full, `since` delta, or windowed range/ids).
pub fn build_home_inbox(
    store: &ConversationStoreInner,
    principal: &str,
    typing: HashMap<String, Vec<String>>,
    params: &HomeInboxParams,
    change_log: Option<&mut HomeChangeLog>,
) -> Result<Value, ConversationError> {
    let window = parse_window(params)?;
    let owners = params
        .owners
        .clone()
        .unwrap_or_else(|| vec!["local".into(), "cloud".into()]);
    if !owners.iter().all(|o| o == "local" || o == "cloud") {
        return Err(ConversationError::BadRequest("bad request: owners".into()));
    }
    let local_only = owners.iter().all(|o| o == "local");
    if params.since.is_some() && !local_only {
        return Err(ConversationError::BadRequest(
            "bad request: since needs owners [\"local\"]".into(),
        ));
    }
    if window.is_some() && !local_only {
        return Err(ConversationError::BadRequest(
            "bad request: offset, limit and ids need owners [\"local\"]".into(),
        ));
    }
    if window.is_some() && params.since.is_some() {
        return Err(ConversationError::BadRequest(
            "bad request: since takes no offset, limit or ids".into(),
        ));
    }
    let scope = match params.scope.as_deref() {
        None => HomeScope::All,
        Some("agents") if window.is_some() => HomeScope::OwnerAndAgents,
        Some("agents") => {
            return Err(ConversationError::BadRequest(
                "bad request: scope needs offset and limit, or ids".into(),
            ));
        }
        Some(_) => {
            return Err(ConversationError::BadRequest(
                "bad request: scope must be \"agents\"".into(),
            ));
        }
    };

    let asks_cloud = owners.iter().any(|o| o == "cloud");
    let asks_local = owners.iter().any(|o| o == "local");
    let cloud_status = if asks_cloud {
        "signed_out"
    } else {
        "not_asked"
    };

    if !asks_local {
        let rows = merge_rows(Vec::new(), Vec::new());
        return Ok(json!({ "me": principal, "rows": rows, "cloud": cloud_status }));
    }

    let summaries = store.list_summaries();
    let states = home_list_states(store.inbox_states(principal));
    let input = HomeInboxInput {
        me: principal,
        states,
        chief_names: std::collections::BTreeMap::new(),
        typing,
        running: HashMap::new(),
        deleted_chiefs: std::collections::BTreeSet::new(),
        preview_words: PreviewWords::english(),
    };

    if let Some(ref win) = window {
        return build_home_window(&summaries, &input, principal, win, scope);
    }

    let rows = merge_rows(home_inbox(&summaries, &input), Vec::new());
    let Some(since) = params.since else {
        return Ok(json!({ "me": principal, "rows": rows, "cloud": cloud_status }));
    };

    let Some(log) = change_log else {
        return Ok(json!({
            "me": principal,
            "rows": rows,
            "cloud": cloud_status,
            "revision": 1,
            "full": true,
        }));
    };
    log.observe(&rows);
    let rev = log.revision();
    let delta = log.since(since);
    format_home_delta(principal, rows, cloud_status, rev, delta)
}

fn parse_window(params: &HomeInboxParams) -> Result<Option<HomeWindow>, ConversationError> {
    if let Some(ref ids) = params.ids {
        if params.offset.is_some() || params.limit.is_some() {
            return Err(ConversationError::BadRequest(
                "bad request: ids takes no offset or limit".into(),
            ));
        }
        if ids.is_empty() || ids.len() > HOME_INBOX_IDS_MAX {
            return Err(ConversationError::BadRequest(format!(
                "bad request: ids must be 1-{HOME_INBOX_IDS_MAX} conversation ids"
            )));
        }
        return Ok(Some(HomeWindow::Ids(ids.clone())));
    }
    match (params.offset, params.limit) {
        (None, None) => Ok(None),
        (_, None) => Err(ConversationError::BadRequest(
            "bad request: offset needs a limit".into(),
        )),
        (offset, Some(limit)) => {
            if !(1..=HOME_INBOX_WINDOW_MAX).contains(&limit) {
                return Err(ConversationError::BadRequest(format!(
                    "bad request: limit must be 1-{HOME_INBOX_WINDOW_MAX}"
                )));
            }
            Ok(Some(HomeWindow::Range {
                offset: usize::try_from(offset.unwrap_or(0)).unwrap_or(usize::MAX),
                limit: usize::try_from(limit).unwrap_or(usize::MAX),
            }))
        }
    }
}

fn build_home_window(
    summaries: &[Summary],
    input: &HomeInboxInput<'_>,
    principal: &str,
    window: &HomeWindow,
    scope: HomeScope,
) -> Result<Value, ConversationError> {
    let heads: Vec<HomeHead<'_>> = summaries.iter().map(HomeHead::of).collect();
    let order = HomeOrder::scoped(&heads, input, scope);
    let by_id: HashMap<&str, &Summary> = summaries.iter().map(|s| (s.id.as_str(), s)).collect();
    let is_ids = matches!(window, HomeWindow::Ids(_));
    let mut rows = Vec::new();
    for (idx, id) in order.select(window) {
        if let Some(sum) = by_id.get(id) {
            let row = order.row(sum, input);
            let mut val = serde_json::to_value(row)
                .map_err(|e| ConversationError::Internal(e.to_string()))?;
            if is_ids && let Value::Object(map) = &mut val {
                map.insert("index".into(), Value::from(idx));
            }
            rows.push(val);
        }
    }
    let mut reply = json!({
        "me": principal,
        "rows": rows,
        "cloud": "not_asked",
        "total": order.total(),
        "window": true,
    });
    if let Value::Object(map) = &mut reply {
        match window {
            HomeWindow::Range { offset, .. } => {
                map.insert("offset".into(), Value::from(*offset));
            }
            HomeWindow::Ids(_) => {
                map.insert("order".into(), Value::from(order.digest()));
            }
        }
    }
    Ok(reply)
}

fn format_home_delta(
    principal: &str,
    rows: Vec<HomeRow>,
    cloud: &str,
    revision: u64,
    delta: HomeDelta,
) -> Result<Value, ConversationError> {
    let (changed, removed) = match delta {
        HomeDelta::Full => {
            return Ok(json!({
                "me": principal,
                "rows": rows,
                "cloud": cloud,
                "revision": revision,
                "full": true,
            }));
        }
        HomeDelta::Since { changed, removed } => (changed, removed),
    };
    let wanted: HashSet<&str> = changed.iter().map(String::as_str).collect();
    let mut changed_rows = Vec::new();
    for (idx, row) in rows.iter().enumerate() {
        if wanted.contains(row.id.as_str()) {
            let mut val = serde_json::to_value(row)
                .map_err(|e| ConversationError::Internal(e.to_string()))?;
            if let Value::Object(map) = &mut val {
                map.insert("index".into(), Value::from(idx));
            }
            changed_rows.push(val);
        }
    }
    Ok(json!({
        "me": principal,
        "rows": changed_rows,
        "removed": removed,
        "total": rows.len(),
        "cloud": cloud,
        "revision": revision,
        "full": false,
    }))
}

fn home_list_states(states: HashMap<String, InboxState>) -> HashMap<String, HomeListState> {
    states
        .into_iter()
        .map(|(id, st)| {
            (
                id,
                HomeListState {
                    pinned: st.pinned,
                    pin_position: st.pin_position,
                    marked_unread: st.marked_unread,
                },
            )
        })
        .collect()
}
