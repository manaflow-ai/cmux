//! Journal cursors make lag/reconnect reconciliation lossless. Only named chats
//! are read, only after a hub event, registration, or daemon startup.
use super::Hub;
use super::watches::{Watch, summary};
use crate::rpc::{RpcError, method};
use crate::server::wait::Until;
use cmux_json::{JsonGet as _, JsonSet as _};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

/// Which text of a turn a watch's `match` is looked for in. A coordinator's "wake me on the
/// helper's DONE reply" watch was spent four times in a day by an interim reply that only
/// promised the marker, or by text in the turn before a tool call (2026-11-27): `reply` and
/// `replyStart` keep it armed until the turn's final reply says it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MatchIn {
    /// Any reply text of the turn, before or after its tool calls: what a match always was.
    #[default]
    Turn,
    /// Only the turn's final reply: the text after its last tool call, thought or plan.
    Reply,
    /// The turn's final reply begins with the text (leading whitespace aside).
    ReplyStart,
}
impl MatchIn {
    pub fn is_turn(&self) -> bool {
        *self == MatchIn::Turn
    }
}
/// A watch's `match` and where it is looked for; `None` for a watch without a match.
type Filter<'a> = Option<(&'a str, MatchIn)>;

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Cursor {
    pub seq: u64,
    /// The first read already moved `seq` to the chat's newest turn (`WATCH_JUMP_MIN`).
    pub jumped: bool,
    pub initial: Option<Value>,
    pub reply: String,
    pub tail: String,
    pub matched: bool,
    pub last_resolve: String,
    pub last_candidate: String,
    pub reply_open: bool,
    pub turn_mark: String,
    pub unread: bool,
    pub permission_wakes: std::collections::BTreeSet<String>,
    pub await_fresh: bool,
}
impl Cursor {
    /// Whether the turn read so far satisfies the filter.
    fn hit(&self, filter: Filter) -> bool {
        match filter {
            None => true,
            Some((_, MatchIn::Turn | MatchIn::Reply)) => self.matched,
            Some((pattern, MatchIn::ReplyStart)) => {
                self.reply_open && self.reply.trim_start().starts_with(pattern)
            }
        }
    }
    pub(super) fn text(&mut self, text: &str, pattern: Option<&str>) {
        if let Some(pattern) = pattern {
            let joined = format!("{}{text}", self.tail);
            self.matched |= joined.contains(pattern);
            self.tail = joined
                .chars()
                .rev()
                .take(pattern.chars().count())
                .collect::<Vec<_>>()
                .into_iter()
                .rev()
                .collect();
        }
        let remaining = (64 * 1024usize).saturating_sub(self.reply.chars().count());
        self.reply.extend(text.chars().take(remaining));
    }
    /// A reply chunk that came as a stub (`hub/paging.rs` `stub_msg`): the serving side said
    /// whether its whole text held the pattern, and kept the text's ends. The head joins the
    /// last chunk's tail, so a match across the two is still found; the tail is what the next
    /// chunk joins.
    fn stub_text(&mut self, omitted: &Value, pattern: Option<&str>) {
        self.text(omitted["textHead"].as_str().unwrap_or(""), pattern);
        self.matched |= omitted["matched"] == true;
        if let (Some(pattern), Some(tail)) = (pattern, omitted["textTail"].as_str()) {
            let skip = tail.chars().count().saturating_sub(pattern.chars().count());
            self.tail = tail.chars().skip(skip).collect();
        }
    }
}
/// The record kinds `collect` reads. A watch's page from a peer asks for these alone: an
/// unfiltered page carried a 1 MB prompt image the 250 ms read gave up on, and the watch asked
/// for the same page every few seconds for good (cosmic-gray, 2026-11-10).
pub const WATCH_KINDS: &[&str] = &[
    "turn_started",
    "agent_message_chunk",
    "tool_call",
    "tool_call_update",
    "agent_thought_chunk",
    "plan",
    "permission_request",
    "permission_reissued",
    "permission_decision",
    "turn_result",
    "auto_resume_exhausted",
    "auto_resume_settled",
    "harness_sandbox_failed",
    "remote_sandbox",
    "status",
];

/// The most a watch's page from a peer may hold, and the most one record in it may: a page
/// always carries its first record, so a record past this goes as a stub (`hub/paging.rs` `fit`)
/// and the page still moves the cursor. A tool call update can carry megabytes of output.
pub const WATCH_PAGE_BYTES: u64 = 64 * 1024;

/// A watch's `_acpmux/events` ask of a peer: after `after`, only `WATCH_KINDS`, bounded in
/// all and per record, with its `match` text: a reply chunk past the bound comes as a stub that
/// says whether its whole text held it (`Cursor::stub_text`).
pub fn remote_page(id: &str, after: u64, pattern: Option<&str>) -> Value {
    json!({"sessionId": id, "afterSeq": after, "limit": 256, "kinds": WATCH_KINDS,
        "maxBytes": WATCH_PAGE_BYTES, "recordMaxBytes": WATCH_PAGE_BYTES, "match": pattern})
}

/// A chat with more records than this at arming is not read from its first record: the first
/// read starts at its newest turn. A turn start resets every fold the read keeps (`reply`, `tail`,
/// `matched`, `turn_mark`), so the older records are nothing the watch reads. A watch armed on a
/// chat of millions of records walked all of it in 64 KB pages, each a scan through cold segments
/// that timed out and began again, and kept the daemon so busy that delivery stalled.
pub const WATCH_JUMP_MIN: u64 = 256;

/// The `_acpmux/events` ask for the newest turn start at the watch's arming boundary.
fn newest_turn_page(id: &str, before: u64) -> Value {
    json!({"sessionId": id, "beforeSeq": before, "limit": 1, "kinds": ["turn_started"]})
}

/// The seq of the first record of a page of events.
fn page_seq(page: &Value) -> Option<u64> {
    page.get("events")?.as_array()?.first()?.get("seq")?.as_u64()
}

pub fn seed(hub: &Hub, key: &str, _pattern: Option<&str>) -> Cursor {
    let s = summary(hub, key);
    let await_fresh =
        s.get_bool("stale") == Some(true) || s.get_str("status") == Some("unreachable");
    let seq = hub
        .resolve(key)
        .map(|local| {
            // A running turn's start is known: read all of it, however long, so its earlier
            // reply chunks (`matchIn: turn`, `replyStart`) and a pending permission are seen
            // exactly as an unbounded look back saw them; only an ended turn is looked for.
            let running =
                local.turn.lock().unwrap_or_else(|e| e.into_inner()).as_ref().map(|t| t.turn_seq);
            match running {
                Some(turn_seq) if turn_seq > 0 => turn_seq - 1,
                _ => {
                    let last = local.meta.lock().unwrap_or_else(|e| e.into_inner()).last_seq;
                    last_turn_start(hub, &local.id, last)
                }
            }
        })
        .unwrap_or(0);
    Cursor { seq, initial: Some(s), await_fresh, ..Default::default() }
}

/// Where a new watch on local chat `id` starts reading: just before its last turn. Only the
/// last turn decides a new watch's first verdict (its reply, its mark, a pending permission;
/// every older turn's state is cleared at the next turn's start), so the records before it
/// need not be read. A watch read the whole journal from seq 0 instead, a 256-record page at a
/// time with a watch-file write per page, on a core worker: 400 pages per watch on a 100k-record
/// chat, which kept ls and hello waiting under the duress bench's bigchat leg ("whatever we
/// need to cut, we cut"). The last turn starts at its `turn_started`, or, in a chat whose
/// turns have none (an adopted one), at the first prompt after the turn before it ended; a
/// chat with neither is read from its start, as before.
///
/// The look back is bounded: only the last `LAST_TURN_SCAN` records before `last_seq` are
/// read, so a new watch costs the same on a 100k-record chat as on a 1k one. A chat whose
/// prompts never end in a `turn_result` (the bench's bigchat chats: a prompt every 4 records,
/// no result) otherwise walked back to seq 0, all 100k records, on every watch_add. When no
/// turn starts inside the window, the watch reads from the window's edge; its first state
/// still comes from the session summary it is seeded with.
pub(crate) fn last_turn_start(hub: &Hub, id: &str, last_seq: u64) -> u64 {
    let floor = last_seq.saturating_sub(LAST_TURN_SCAN);
    let (mut start, mut results) = (None, 0);
    let _ = hub.store.scan_back(
        id,
        floor,
        u64::MAX,
        &|dir, kind| {
            dir != b"mux" || !matches!(kind, b"turn_started" | b"turn_result" | b"user_message")
        },
        // A line whose head does not read reaches here unskipped.
        &mut |e| {
            if e.dir != "mux" {
                return true;
            }
            match e.kind.as_str() {
                "turn_started" => {
                    start = Some(e.seq);
                    false
                }
                "user_message" => {
                    start = Some(e.seq);
                    true
                }
                "turn_result" => {
                    results += 1;
                    results < 2 || start.is_none()
                }
                _ => true,
            }
        },
    );
    start.map_or(floor, |seq| seq.saturating_sub(1))
}

/// How many records a new watch looks back for its chat's last turn: 16 of its 256-record
/// pages at most, whatever the chat's length.
pub(crate) const LAST_TURN_SCAN: u64 = 4096;
/// The state a watch wakes with when its session's turn failed. Before it, a watch with a
/// `match` never woke for one: the turn had no reply to match, so its watcher waited on, told
/// nothing. On one lane host on 2026-11-29, 49 of its 50 live watches had a `match` (a final
/// report's first word), and two lanes' turns that failed on a refused model route woke none.
/// A turn the hub retries by itself wakes only once its retries are over.
pub(crate) const FAILED: &str = "failed";

/// Whether a watch waits for a turn's end (`ready` or `done`), so a failed turn wakes it.
fn ends_turns(until: &[String]) -> bool {
    until.iter().any(|u| u == "ready" || u == "done")
}

fn selected(until: &[String], s: &Value) -> Option<&'static str> {
    if s.get_bool("stale") == Some(true) || s.get_str("status") == Some("unreachable") {
        return None;
    }
    ["permission", "closed", "done", "ready"].into_iter().find(|state| {
        until.iter().any(|u| u == state) && Until::parse(state).is_some_and(|u| u.matches(s))
    })
}
/// Each candidate is journal-backed. Two turns ending between handler runs
/// yield two entries; a later turn cannot hide an earlier permission/resolve.
pub async fn collect(hub: &Hub, w: &mut Watch, key: &str) -> Result<(Vec<String>, bool), RpcError> {
    let mut s = summary(hub, key);
    // A start's reply can beat the linked peer's inventory notification. The watch
    // already holds the returned exact id: ask its journal before calling it closed.
    let linked = hub.resolve_remote(key).map(|(peer, id, _)| (peer, id)).or_else(|| {
        let (host, id) = key.split_once('/')?;
        Some((hub.peer(host)?, id.to_owned()))
    });
    let filter: Filter = w.match_text.as_deref().map(|p| (p, w.match_in));
    let c = w
        .cursors
        .get_mut(key)
        .ok_or_else(|| RpcError::internal("watch source has no saved cursor"))?;
    let mut found = Vec::new();
    let mut candidates = Vec::new();
    let mut end = None;
    let mut more = false;
    let mut through = None;
    // Start at the newest turn at arming, even if later turns have already run.
    // The reverse page's before bound is exclusive.
    if c.seq == 0
        && !c.jumped
        && let Some(armed) = c.initial.as_ref().and_then(|i| i["lastSeq"].as_u64())
        && armed > WATCH_JUMP_MIN
    {
        let before = armed.saturating_add(1);
        let newest: Option<Option<u64>> = if let Ok(local) = hub.resolve(key) {
            crate::hub::EventFilter::parse(Some(&json!(["turn_started"])))
                .ok()
                .and_then(|f| hub.events_page(&local.id, 0, Some(before), 1, None, true, &f).ok())
                .map(|p| p.events.first().map(|e| e.seq))
        } else if let Some((peer, id)) = &linked {
            match tokio::time::timeout(
                std::time::Duration::from_millis(250),
                peer.request(method::MUX_EVENTS, newest_turn_page(id, before)),
            )
            .await
            {
                Ok(Ok(page)) => Some(page_seq(&page)),
                _ => None,
            }
        } else if let Some(row) = hub.mesh_book_row(key)
            && let Some(mesh) = hub.mesh.get()
            && hub.mesh_may_route(key)
        {
            crate::server::mesh_relay::read::read(
                mesh.as_ref(),
                &row.peer,
                &row.receipt.mux_session_id,
                method::MUX_EVENTS,
                &newest_turn_page(&row.receipt.mux_session_id, before),
            )
            .await
            .ok()
            .map(|page| page_seq(&page))
        } else {
            None
        };
        // No answer (a timeout) leaves the read from the start to be asked again on the next one.
        if let Some(turn) = newest {
            c.jumped = true;
            if let Some(turn) = turn.filter(|seq| *seq <= armed) {
                c.seq = turn.saturating_sub(1);
            }
        }
    }
    {
        let events: Vec<crate::store::EventRecord> = if let Ok(local) = hub.resolve(key) {
            hub.events(&local.id, c.seq, 256).map_err(|e| RpcError::internal(e.to_string()))?
        } else if let Some((peer, id)) = linked {
            let answer = tokio::time::timeout(
                std::time::Duration::from_millis(250),
                peer.request(method::MUX_EVENTS, remote_page(&id, c.seq, w.match_text.as_deref())),
            )
            .await
            .map_err(|_| RpcError::internal("peer watch page timed out"))?;
            let page = match answer {
                Ok(page) => {
                    s.set("missing", json!(false));
                    page
                }
                Err(error)
                    if error.code == RpcError::not_found("").code
                        && s.get_bool("missing") == Some(true) =>
                {
                    json!({"events": []})
                }
                Err(error) => return Err(error),
            };
            end = page.get_u64("lastSeq");
            more = page.get_bool("hasMore") == Some(true);
            let events: Vec<crate::store::EventRecord> =
                serde_json::from_value(page.get("events").cloned().unwrap_or_default())
                    .map_err(|e| RpcError::internal(format!("watch events: {e}")))?;
            // The page holds only the kinds read below: the records it passed over (a prompt
            // and its images, tool output) are read all the same, so the cursor moves past
            // them and the next page never asks for them again.
            through = page.get("pageThrough").and_then(Value::as_u64);
            events
        } else if let Some(row) = hub.mesh_book_row(key)
            && let Some(mesh) = hub.mesh.get()
            && hub.mesh_may_route(key)
        {
            let id = &row.receipt.mux_session_id;
            let page = crate::server::mesh_relay::read::read(
                mesh.as_ref(),
                &row.peer,
                id,
                method::MUX_EVENTS,
                &remote_page(id, c.seq, w.match_text.as_deref()),
            )
            .await?;
            end = page.get_u64("lastSeq");
            more = page.get_bool("hasMore") == Some(true);
            through = page.get("pageThrough").and_then(Value::as_u64);
            serde_json::from_value(page.get("events").cloned().unwrap_or_default())
                .map_err(|e| RpcError::internal(format!("hub watch events: {e}")))?
        } else {
            Vec::new()
        };
        more |= events.len() == 256;
        let before = c.seq;
        for e in events {
            if e.seq <= c.seq {
                continue;
            }
            if c.initial.as_ref().is_some_and(|i| e.seq > i["lastSeq"].as_u64().unwrap_or(0)) {
                initial(&w.until, filter, key, c, &mut found);
            }
            c.seq = e.seq;
            match (e.dir.as_str(), e.kind.as_str()) {
                ("mux", "turn_started") => {
                    c.reply_open = false;
                    c.tail.clear();
                    c.matched = false;
                    c.turn_mark.clear();
                }
                ("in", "agent_message_chunk")
                    if e.msg.pointer("/params/_meta/acpmux/subagent").is_none()
                        && e.msg.pointer("/_meta/acpmux/omitted/subagent").is_none() =>
                {
                    if !c.reply_open {
                        c.reply.clear();
                        c.reply_open = true;
                        if !w.match_in.is_turn() {
                            // A new reply segment: text before the tool call it follows is not
                            // the final reply, so it no longer counts.
                            c.matched = false;
                            c.tail.clear();
                        }
                    }
                    if let Some(omitted) = e.msg.pointer("/_meta/acpmux/omitted") {
                        c.stub_text(omitted, w.match_text.as_deref());
                    } else {
                        c.text(
                            e.msg
                                .pointer("/params/update/content/text")
                                .and_then(Value::as_str)
                                .unwrap_or(""),
                            w.match_text.as_deref(),
                        );
                    }
                }
                ("in", "tool_call" | "tool_call_update" | "agent_thought_chunk" | "plan") => {
                    c.reply_open = false;
                    if !w.match_in.is_turn() {
                        // A turn that ends on this has no final reply text to match.
                        c.matched = false;
                        c.tail.clear();
                    }
                }
                ("mux", "permission_request" | "permission_reissued")
                    if w.until.iter().any(|u| u == "permission") =>
                {
                    candidates.push((
                        "permission",
                        format!("permission:{}", e.msg.get("permissionId").unwrap_or(&Value::Null)),
                    ));
                }
                ("mux", "permission_decision") => {
                    c.permission_wakes.remove(&format!(
                        "permission:{}",
                        e.msg.get("permissionId").unwrap_or(&Value::Null)
                    ));
                }
                ("mux", "harness_sandbox_failed" | "remote_sandbox")
                    if w.until.iter().any(|u| u == "blocked") =>
                {
                    if let Some(error) =
                        e.msg.get("error").or_else(|| e.msg.get("refused")).and_then(Value::as_str)
                    {
                        c.reply = format!(
                            "{error}\nCheck the chat's permission level on its machine; restart it with Full access only when authorized, or choose a folder and tools its sandbox permits."
                        );
                        candidates.push(("blocked", format!("sandbox:{}", e.seq)));
                    }
                }
                ("mux", "turn_result") => {
                    c.turn_mark = format!("turn:{}", e.msg.get("turnId").unwrap_or(&Value::Null));
                    c.unread =
                        e.msg.get("unread").or_else(|| s.get("unread")) == Some(&Value::Bool(true));
                    let blocked = w.until.iter().any(|u| u == "blocked")
                        && (e.msg.get_str("status") == Some("failed")
                            || crate::session_liveness::blocked_reply(&c.reply).is_some());
                    if blocked {
                        if let Some(error) = e.msg.get_str("errorText") {
                            c.reply = error.to_owned();
                        }
                        candidates.push(("blocked", c.turn_mark.clone()));
                    }
                    // A failed turn wakes a watch that waits for a turn's end, `match` or not
                    // (`FAILED`), once nothing retries it: at once, or when its retries end.
                    let error =
                        (!blocked && e.msg.get_str("status") == Some("failed")).then(|| {
                            e.msg
                                .get_str("errorText")
                                .or_else(|| e.msg.get_str("error"))
                                .unwrap_or("")
                        });
                    let failed = error.is_some_and(|error| {
                        c.reply =
                            if error.is_empty() { "the turn failed" } else { error }.to_owned();
                        ends_turns(&w.until)
                            && crate::turn_errors::resume_cause(error, error).is_none()
                    });
                    if failed {
                        candidates.push((FAILED, c.turn_mark.clone()));
                    }
                    let status = if e.msg.get_u64("pendingPermissions").unwrap_or(0) > 0 {
                        "waiting"
                    } else {
                        "ready"
                    };
                    if let Some(state) =
                        selected(&w.until, &json!({"status": status, "unread": c.unread}))
                    {
                        // Permission wakes have their own journal identity.
                        if state != "permission" && !blocked && !failed {
                            candidates.push((state, c.turn_mark.clone()));
                        }
                    }
                }
                // The retries of a failed turn are over and it stays failed (`hub/auto_resume.rs`).
                // A person's Stop ends them too: that is no failure to tell anyone of.
                ("mux", "auto_resume_exhausted" | "auto_resume_settled")
                    if ends_turns(&w.until) && e.msg.get_str("why") != Some("stopped") =>
                {
                    let attempts = e
                        .msg
                        .get_u64("attempts")
                        .map_or(String::new(), |n| format!(" after {n} tries"));
                    c.reply = format!("Its retries gave up{attempts}. Last error: {}", c.reply);
                    let turn = e.msg.get("turnId").unwrap_or(&Value::Null);
                    candidates.push((FAILED, format!("retries:{turn}")));
                }
                ("mux", "status") if e.msg.get_str("status") == Some("closed") => {
                    if let Some(state) = selected(&w.until, &json!({"status": "closed"})) {
                        candidates.push((state, "closed".into()));
                    }
                }
                ("mux", "status") if !c.turn_mark.is_empty() => {
                    if let Some(state) = selected(
                        &w.until,
                        &json!({"status": e.msg.get("status"), "unread": c.unread}),
                    ) && state != "permission"
                    {
                        candidates.push((state, c.turn_mark.clone()));
                    }
                }
                _ => {}
            }
            emit(filter, key, &s, c, &mut candidates, &mut found);
        }
        emit(filter, key, &s, c, &mut candidates, &mut found);
        // `pageThrough` never passes a record the page held back for its byte bound (the page
        // then ends on its own last record), so nothing the watch reads is skipped.
        if let Some(through) = through.filter(|t| *t > c.seq && end.is_none_or(|end| *t <= end)) {
            c.seq = through;
        }
        if c.seq > before && (more || end.is_some_and(|end| c.seq < end)) {
            return Ok((found, true));
        }
    }
    if c.await_fresh {
        // A cached offline row is no initial verdict. Reconcile its journal first,
        // then evaluate the first fresh inventory even when no new record exists.
        c.initial = Some(s.clone());
        c.await_fresh = false;
    }
    initial(&w.until, filter, key, c, &mut found);
    if s.get_bool("missing") == Some(true)
        && let Some(state) = selected(&w.until, &s)
    {
        emit(filter, key, &s, c, &mut vec![(state, "closed".into())], &mut found);
    }
    Ok((found, false))
}
fn initial(until: &[String], filter: Filter, key: &str, c: &mut Cursor, found: &mut Vec<String>) {
    if let Some(s) = c.initial.take()
        && let Some(state) = selected(until, &s)
    {
        // A match watch looks for its text in turns that end after it was armed: the turn that
        // had already ended (the journal read from its start) is no news. Without this a watch
        // armed on a helper whose last reply held the text fired at once and was spent.
        // It stays no news: that turn is spent, so a later status record that names it again
        // (the agent hibernating to idle, or resuming to ready) does not wake the watch either.
        // Without this, a one-shot `match` watch armed on a ready helper whose last reply held
        // the text fired minutes later, at the helper's hibernation, on that old turn.
        if filter.is_some() && matches!(state, "ready" | "done") {
            c.last_resolve = if c.turn_mark.is_empty() {
                let turn = s.pointer("/lastTurn/turnId").unwrap_or(&Value::Null);
                format!("turn:{turn}")
            } else {
                c.turn_mark.clone()
            };
            return;
        }
        let mark = if state == "closed" {
            "closed".into()
        } else if matches!(state, "ready" | "done")
            && s.pointer("/lastTurn/turnId").is_some_and(|t| !t.is_null())
        {
            format!("turn:{}", s.pointer("/lastTurn/turnId").unwrap_or(&Value::Null))
        } else if !c.last_candidate.is_empty() {
            c.last_candidate.clone()
        } else {
            format!("initial:{}", c.seq)
        };
        emit(filter, key, &s, c, &mut vec![(state, mark)], found);
    }
}
fn emit(
    filter: Filter,
    key: &str,
    s: &Value,
    c: &mut Cursor,
    candidates: &mut Vec<(&str, String)>,
    found: &mut Vec<String>,
) {
    for (state, mark) in candidates.drain(..) {
        c.last_candidate = mark.clone();
        if c.initial.is_some() {
            continue;
        }
        if c.last_resolve == mark || (state != FAILED && !c.hit(filter)) {
            continue;
        }
        if state == "permission" && !c.permission_wakes.insert(mark.clone()) {
            continue;
        }
        c.last_resolve = mark;
        let name = s["name"].as_str().unwrap_or(key);
        let reply: String = crate::secret_scan::mask(&c.reply).chars().take(400).collect();
        let next = if state == "blocked" {
            // retry-prompt-ok: the person chooses Full access or a narrower folder; retrying unchanged repeats the refusal
            // retry-prompt-ok: the sandbox refused this folder and tools, so the person must pick different ones or authorize Full access; the same request again cannot pass.
            "\nIf the remote sandbox refused the work, choose Full access on the starting machine only when authorized, or retry with a folder and tools that sandbox permits."
        } else {
            ""
        };
        found.push(format!("{name} ({key}) is {state}. Last reply: {reply}{next}\nacpmux last {key}\nacpmux history {key}\nacpmux pending"));
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "watch_events_tests.rs"]
mod tests;
