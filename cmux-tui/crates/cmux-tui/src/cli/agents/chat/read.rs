//! The start of a transcript read. A tail is still printed in reading order,
//! and its cursor follows new activity with the same --after as a forward page.

use super::{
    CallFailure, ChatCommand, DEFAULT_READ_LIMIT, EVENT_PAGE, GlobalArgs, MAX_EVENT_PAGES,
    MAX_READ_LIMIT, Transcript, UsageError, acp, load, not_run, scoped_chat,
};
use cmux_json::JsonSet as _;
use serde_json::{Value, json};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(in crate::cli) enum ReadFrom {
    After(u64),
    Tail,
}

pub(super) fn parse(target: String, rest: &[&str]) -> Result<ChatCommand, UsageError> {
    let mut after = None;
    let mut tail = false;
    let mut limit = DEFAULT_READ_LIMIT;
    let mut words = rest.iter().copied();
    while let Some(word) = words.next() {
        if word == "--tail" {
            tail = true;
            continue;
        }
        let (flag, value) = match word.split_once('=') {
            Some(pair) => pair,
            None => (
                word,
                words.next().ok_or_else(|| {
                    UsageError::new(format!("agents chat read: {word} needs a value"))
                })?,
            ),
        };
        match flag {
            "--after" => {
                after = Some(value.parse().map_err(|_| {
                    UsageError::new("agents chat read: --after must be an item id")
                })?);
            }
            "--limit" => {
                limit =
                    value.parse().ok().filter(|n| (1..=MAX_READ_LIMIT).contains(n)).ok_or_else(
                        || {
                            UsageError::new(format!(
                                "agents chat read: --limit must be from 1 to {MAX_READ_LIMIT}"
                            ))
                        },
                    )?;
            }
            other => {
                return Err(UsageError::new(format!(
                    "agents chat read: unexpected argument {other:?}"
                )));
            }
        }
    }
    let from = match (tail, after) {
        (true, Some(_)) => {
            return Err(UsageError::new(
                crate::localization::catalog().app_control.chat_read_conflict,
            ));
        }
        (true, None) => ReadFrom::Tail,
        (false, after) => ReadFrom::After(after.unwrap_or(0)),
    };
    Ok(ChatCommand::Read { target, from, limit })
}

pub(super) fn run(
    global: &GlobalArgs,
    target: &str,
    from: ReadFrom,
    limit: usize,
) -> Result<Value, CallFailure> {
    let found = scoped_chat(global, target)?;
    let chat = &found.id;
    let page = match from {
        ReadFrom::After(after) => {
            load(after, limit, |cursor| acp::events(chat, cursor, EVENT_PAGE, found.socket()))
                .map(|(transcript, more, cursor)| transcript.page(chat, after, limit, more, cursor))
        }
        ReadFrom::Tail => {
            tail(chat, limit, |before| acp::events_before(chat, before, EVENT_PAGE, found.socket()))
        }
    };
    page.map_err(|error| {
        not_run("chat.unavailable", format!("cannot read chat {chat}: {error}"), json!({}))
    })
}

/// A read page (`cmux chat read`'s shape) of `events`, a chat's records oldest first that another
/// place read: a chat on a Cloud VM, whose records its machine prints (cloud_start_chat.rs
/// `read_existing`). `more_before`: older records exist that `events` does not hold.
pub(in crate::cli) fn page_of_events(
    chat: &str,
    events: &[Value],
    from: ReadFrom,
    limit: usize,
    more_before: bool,
) -> Value {
    let mut transcript = Transcript::default();
    for event in events {
        transcript.apply(event);
    }
    let cursor = events.iter().filter_map(|event| event["seq"].as_u64()).max().unwrap_or(0);
    let mut page = match from {
        ReadFrom::After(after) => transcript.page(chat, after, limit, false, cursor),
        ReadFrom::Tail => transcript.tail_page(chat, limit, more_before, cursor),
    };
    if more_before {
        page.set("older_not_read", json!(true));
    }
    page
}

/// Fetch only as much history as can contribute to the last `limit` items.
/// Pages arrive newest page first, with records in chronological order within
/// each page. Count complete starts per page, then replay the newer pages once
/// so streamed text and tool updates can cross a page boundary.
fn tail(
    chat: &str,
    limit: usize,
    mut events_before: impl FnMut(u64) -> Result<Value, String>,
) -> Result<Value, String> {
    let mut before = u64::MAX;
    let mut needed = limit;
    let mut newer: Vec<Vec<Value>> = Vec::new();
    let mut scanned = 0;
    loop {
        let mut page = events_before(before)?;
        let events = page
            .get_mut("events")
            .and_then(Value::as_array_mut)
            .map(std::mem::take)
            .unwrap_or_default();
        let oldest = events.first().and_then(|event| event["seq"].as_u64());
        let more = page["hasMore"] == true && oldest.is_some_and(|seq| seq > 1 && seq < before);
        let mut transcript = Transcript::default();
        for event in &events {
            transcript.apply(event);
            scanned = scanned.max(event["seq"].as_u64().unwrap_or(0));
        }
        needed = needed.saturating_sub(transcript.items.len() - transcript.leading_fragment(more));
        if needed == 0 || !more || newer.len() + 1 == MAX_EVENT_PAGES {
            for event in newer.iter().rev().flatten() {
                transcript.apply(event);
            }
            return Ok(transcript.tail_page(chat, limit, more, scanned));
        }
        before = oldest.unwrap_or(0);
        newer.push(events);
    }
}

impl Transcript {
    /// At a cut through an answer we have neither its original id nor the
    /// full text to mask. Never expose that suffix as a standalone answer.
    fn leading_fragment(&self, more: bool) -> usize {
        usize::from(more && self.items.first().is_some_and(|item| item.role == "assistant"))
    }

    fn tail_page(&self, chat: &str, limit: usize, more: bool, scanned: u64) -> Value {
        let skip = self.leading_fragment(more);
        let mut indices = self.bounded(self.items.iter().enumerate().skip(skip).rev(), limit);
        indices.reverse();
        let omitted = self.items.len() - indices.len();
        // If the first returned item is unfinished, resume just before it.
        let after = self.items.get(omitted).map_or(0, |item| item.id.saturating_sub(1));
        let mut page = self.render_page(chat, after, &indices, false, scanned);
        if omitted > 0 || more {
            page.set("older_not_read", json!(true));
        }
        page
    }
}
