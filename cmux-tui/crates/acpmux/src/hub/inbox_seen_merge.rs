//! Part of the chat inbox (`inbox.rs`): a merge notice for the chat's own PR that the chat has
//! already seen never wakes it.
//!
//! glaeda's land queue tells the requester of each of its merges (`glaeda land: URL merged at
//! SHA`, sender `glaeda-land`, class result, `--within 60s`). At send time glaeda quiets only a
//! requester with a live `wait pr`; anything else the chat did to learn of the merge (a
//! `pr_state` call, a land notice, a `gh pr view`, its own recap saying "merged") happened in
//! the chat, where glaeda cannot see it. On one host, 2026-11-29 from 12:00Z: 35 merge notices,
//! 19 of them followed by no tool call at all; several came minutes after the chat's own recap
//! said the PR merged, or repeated a merge notice it had already taken. Leo: "not getting
//! swamped by our own wake-ups, our own tool calls".
//!
//! So the check moves to delivery: the tap feeds every tool call's input and output
//! ([`observe_update`]) and each turn's last reply ([`observe_text`]) to a small per-chat ring of
//! the PRs it saw merged. At each review ([`fold_seen`]) a new merge notice whose PR the chat saw
//! merged within [`SEEN_WINDOW_MS`] before it came, or whose merge an earlier notice already
//! told it, is folded (`inbox_page_rule.rs` `Verdict::Fold`): it starts no turn and no flush,
//! and rides along with the next notice. Nothing is dropped. The ring is in memory only, as the
//! verdict is: after a restart the notice wakes as before (fail open).

use super::*;
use regex::Regex;
use std::collections::{HashMap, VecDeque};
use std::sync::{LazyLock, Mutex};

/// How long before a notice a sighting of its merge still counts.
pub(super) const SEEN_WINDOW_MS: u64 = 15 * 60 * 1000;
/// Sightings kept per chat, newest last.
const RING: usize = 64;
/// Chats kept; the one seen longest ago goes first.
const CHATS: usize = 512;
/// The longest text read for refs: a huge tool output is mostly not about merges.
const MAX_TEXT: usize = 256 * 1024;

/// A PR the chat saw merged: its repo when the sighting named it (`owner/repo`, lowercase).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct Seen {
    pub(super) repo: Option<String>,
    pub(super) number: u64,
    pub(super) at: u64,
}

#[derive(Default)]
struct Chat {
    seen: VecDeque<Seen>,
    touched: u64,
}

static CHATS_SEEN: LazyLock<Mutex<HashMap<String, Chat>>> = LazyLock::new(Default::default);

static NOTICE: LazyLock<Option<Regex>> = LazyLock::new(|| {
    Regex::new(r"glaeda land: https://github\.com/([\w.-]+/[\w.-]+)/pull/(\d+) merged").ok()
});
static URL_REF: LazyLock<Option<Regex>> =
    LazyLock::new(|| Regex::new(r"github\.com/([\w.-]+/[\w.-]+)/pull/(\d+)").ok());
static HASH_REF: LazyLock<Option<Regex>> =
    LazyLock::new(|| Regex::new(r"(?:([\w.-]+/[\w.-]+))?#(\d{2,})\b").ok());
static NUMBER_REF: LazyLock<Option<Regex>> =
    LazyLock::new(|| Regex::new(r#""(?:number|pr)"\s*:\s*"?(\d{2,})"#).ok());

/// Lines that say "merged" without saying it happened.
const NOT_YET: &[&str] = &[
    "not merged",
    "unmerged",
    "be merged",
    "once merged",
    "until merged",
    "when merged",
    "if merged",
    "get merged",
    "gets merged",
    "merged: false",
    "\"merged\":false",
    "\"merged\": false",
    "mergedat\":null",
    "mergedat\": null",
    "not yet merged",
];

/// The PR of a glaeda merge notice: `(owner/repo, number)`, the repo lowercase.
pub(super) fn merge_notice(item: &Item) -> Option<(String, u64)> {
    let sender = item.tool_notice.as_ref().and_then(|n| n.get("sender")).and_then(Value::as_str);
    if sender != Some("glaeda-land") && item.from != "glaeda-land" {
        return None;
    }
    let c = NOTICE.as_ref()?.captures(&item.text)?;
    Some((c[1].to_ascii_lowercase(), c[2].parse().ok()?))
}

/// The PRs a text says merged, line by line: a line that says "merged" (and not "not merged",
/// "once merged", ...) names them as `owner/repo#N`, `#N`, a PR URL or `"number": N`.
pub(super) fn merged_refs(text: &str) -> Vec<(Option<String>, u64)> {
    let mut out = Vec::new();
    let (Some(url), Some(hash), Some(number)) =
        (URL_REF.as_ref(), HASH_REF.as_ref(), NUMBER_REF.as_ref())
    else {
        return out;
    };
    let text = &text[..floor_char(text, MAX_TEXT)];
    for line in text.lines() {
        let lower = line.to_ascii_lowercase();
        if !lower.contains("merged") || NOT_YET.iter().any(|n| lower.contains(n)) {
            continue;
        }
        for c in url.captures_iter(&lower) {
            if let Ok(n) = c[2].parse() {
                out.push((Some(c[1].to_owned()), n));
            }
        }
        for c in hash.captures_iter(&lower) {
            if let Ok(n) = c[2].parse() {
                out.push((c.get(1).map(|r| r.as_str().to_owned()), n));
            }
        }
        for c in number.captures_iter(&lower) {
            if let Ok(n) = c[1].parse() {
                out.push((None, n));
            }
        }
    }
    out.dedup();
    out
}

fn floor_char(text: &str, max: usize) -> usize {
    let mut end = text.len().min(max);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    end
}

/// Every string in a tool update's input and output, and each object that says it is merged
/// (`"state": "MERGED"`, `"merged": true`) by its number.
fn update_refs(update: &Value) -> Vec<(Option<String>, u64)> {
    fn walk(v: &Value, out: &mut Vec<(Option<String>, u64)>, budget: &mut usize) {
        match v {
            Value::String(s) if *budget > 0 => {
                *budget = budget.saturating_sub(s.len());
                out.extend(merged_refs(s));
            }
            Value::Array(a) => a.iter().for_each(|v| walk(v, out, budget)),
            Value::Object(o) => {
                let merged = o.get("merged").and_then(Value::as_bool) == Some(true)
                    || o.get("state")
                        .and_then(Value::as_str)
                        .is_some_and(|s| s.eq_ignore_ascii_case("merged"));
                if merged {
                    let n = ["number", "pr"].iter().find_map(|k| o.get(*k).and_then(Value::as_u64));
                    if let Some(n) = n {
                        out.push((None, n));
                    }
                }
                o.values().for_each(|v| walk(v, out, budget));
            }
            _ => {}
        }
    }
    let mut out = Vec::new();
    let mut budget = MAX_TEXT;
    for key in ["rawInput", "rawOutput", "content"] {
        if let Some(v) = update.get(key) {
            walk(v, &mut out, &mut budget);
        }
    }
    out
}

fn note(session: &str, refs: Vec<(Option<String>, u64)>, now: u64) {
    if refs.is_empty() {
        return;
    }
    let mut chats = CHATS_SEEN.lock().unwrap_or_else(|e| e.into_inner());
    if !chats.contains_key(session) && chats.len() >= CHATS {
        let oldest = chats.iter().min_by_key(|(_, c)| c.touched).map(|(k, _)| k.clone());
        if let Some(oldest) = oldest {
            chats.remove(&oldest);
        }
    }
    let chat = chats.entry(session.to_owned()).or_default();
    chat.touched = now;
    for (repo, number) in refs {
        chat.seen.retain(|s| !(s.number == number && s.repo == repo));
        chat.seen.push_back(Seen { repo, number, at: now });
        while chat.seen.len() > RING {
            chat.seen.pop_front();
        }
    }
}

/// A live tool call or update of `session`'s (`stalled_turn.rs` `note_tool_update`).
pub(in crate::hub) fn observe_update(session: &str, update: &Value, now: u64) {
    note(session, update_refs(update), now);
}

/// A text the chat wrote or read, its turn's last reply among them (`turns/finish.rs`).
pub(in crate::hub) fn observe_text(session: &str, text: &str, now: u64) {
    note(session, merged_refs(text), now);
}

/// Whether `session` saw `repo#number` merged at or after `since`.
fn saw(session: &str, repo: &str, number: u64, since: u64) -> bool {
    let chats = CHATS_SEEN.lock().unwrap_or_else(|e| e.into_inner());
    chats.get(session).is_some_and(|c| {
        c.seen.iter().any(|s| {
            s.number == number && s.at >= since && s.repo.as_deref().is_none_or(|r| r == repo)
        })
    })
}

/// Folds each new merge notice the chat already saw (module docs); returns the folded ones as
/// `(prompt id, owner/repo#N, why)`, for the caller to log once the inbox is let go.
pub(super) fn fold_seen(session: &str, inbox: &mut Inbox) -> Vec<(String, String, &'static str)> {
    let mut folded = Vec::new();
    for at in 0..inbox.items.len() {
        let Some(item) = inbox.items.get(at) else { break };
        if item.noticed || item.verdict == Some(page_rule::Verdict::Fold) {
            continue;
        }
        let Some((repo, number)) = merge_notice(item) else { continue };
        let since = item.at.saturating_sub(SEEN_WINDOW_MS);
        let told = inbox
            .items
            .iter()
            .take(at)
            .any(|i| i.noticed && merge_notice(i).is_some_and(|p| p == (repo.clone(), number)));
        let why = if told {
            "told"
        } else if saw(session, &repo, number, since) {
            "seen"
        } else {
            continue;
        };
        let Some(item) = inbox.items.get_mut(at) else { break };
        item.verdict = Some(page_rule::Verdict::Fold);
        folded.push((item.prompt_id.clone(), format!("{repo}#{number}"), why));
    }
    folded
}

impl Hub {
    /// The turn's last reply, for the merges it says happened ([`observe_text`]).
    pub(in crate::hub) fn note_seen_merges_reply(&self, session: &Session) {
        let reply = {
            let st = session.stream.lock().unwrap_or_else(|e| e.into_inner());
            if !st.trailing_text.to_ascii_lowercase().contains("merged") {
                return;
            }
            st.trailing_text.clone()
        };
        observe_text(&session.id, &reply, crate::store::now_ms());
    }

    /// [`fold_seen`] for `session`, each fold logged (`inbox_seen_merge`).
    pub(super) fn fold_seen_merges(&self, session: &Session) {
        let folded = fold_seen(&session.id, &mut session.inbox());
        for (id, pr, why) in folded {
            self.append(
                session,
                "mux",
                "inbox_seen_merge",
                serde_json::json!({"promptId": id, "pr": pr, "why": why}),
            );
        }
    }
}

#[cfg(test)]
#[path = "inbox_seen_merge_tests.rs"]
mod tests;
