//! Projected per-chat surge triage journal and persistent retry backoff state
//! (a child of `hub/surge_triage.rs`).

use super::*;
use std::sync::{LazyLock, Mutex};

/// A failed pass is tried again this many times, then waits for the next call.
pub(crate) const RETRIES: u32 = 5;
/// The first retry's wait; each next one doubles it up to [`MAX_RETRY_BACKOFF`].
pub(crate) const RETRY_AFTER: Duration = Duration::from_secs(30);
/// Upper bound on surge triage retry backoff when the small model repeatedly fails or times out.
pub(crate) const MAX_RETRY_BACKOFF: Duration = Duration::from_secs(15 * 60);

/// Exponential retry wait for `failures` consecutive failed/undecided passes, capped at
/// [`MAX_RETRY_BACKOFF`].
pub(crate) fn retry_backoff(failures: u32) -> Duration {
    let shift = failures.saturating_sub(1).min(10);
    RETRY_AFTER.saturating_mul(1u32 << shift).min(MAX_RETRY_BACKOFF)
}

type BackoffKey = (usize, String);

static BACKOFF: LazyLock<Mutex<HashMap<BackoffKey, (u32, std::time::Instant)>>> =
    LazyLock::new(Default::default);

fn key(hub: &Hub, id: &str) -> BackoffKey {
    (hub as *const Hub as usize, id.to_owned())
}

pub(super) fn backoff_get(hub: &Hub, id: &str) -> Option<(u32, std::time::Instant)> {
    BACKOFF.lock().unwrap_or_else(|e| e.into_inner()).get(&key(hub, id)).copied()
}

pub(super) fn backoff_set(hub: &Hub, id: &str, failures: u32, until: std::time::Instant) {
    BACKOFF.lock().unwrap_or_else(|e| e.into_inner()).insert(key(hub, id), (failures, until));
}

pub(super) fn backoff_clear(hub: &Hub, id: &str) {
    BACKOFF.lock().unwrap_or_else(|e| e.into_inner()).remove(&key(hub, id));
}

/// A chat's surge triage state, projected from its records and kept between passes
/// (`Hub::surge_triage_journals`): a pass reads only the records past [`Journal::cursor`]. A
/// restart starts from none and reads the chat's records once. Every read is idempotent, so a
/// kept record read again, or this pass's own records read back, change nothing.
#[derive(Default)]
pub(crate) struct Journal {
    /// The last record seq read.
    pub(super) cursor: u64,
    /// Held messages no record decided yet, oldest first.
    pub(super) held: Vec<triage::Held>,
    /// The recipient's own grants of its threads to owner sessions.
    pub(super) grants: Owners,
    /// Undelivered digests: their items by prompt id.
    pub(super) owed: BTreeMap<String, BTreeMap<String, Line>>,
    pub(super) delivered: BTreeSet<String>,
    /// What its digests told whom, for [`triage::mark_repeats`].
    pub(super) told: triage::Told,
    /// Whether the scan has started (a fork's inherited prefix is decided then).
    pub(super) started: bool,
    /// A fork's records copied from its parent, before its `forked` marker: none of them is
    /// this chat's (the parent's held messages, grants and owed digests stay the parent's).
    pub(super) inherited: bool,
    /// `needs_this_session` items: prompt id to thread, while unread.
    pub(super) open: BTreeMap<String, String>,
    /// Held messages filed fyi by rule ([`triage::Held::fyi_by_rule`]) until their triage
    /// record is read: an older pass's `needs_this_session` for one never opens it.
    pub(super) fyi: BTreeSet<String>,
    /// Held messages that need the person ([`triage::needs_person`]), by prompt id.
    pub(super) person: BTreeSet<String>,
}

impl Journal {
    /// One journal event of `kind`, written at `at` (ms).
    pub(super) fn read(&mut self, kind: &str, msg: &Value, at: u64) {
        match kind {
            "inbox" => {
                if let Some(h) = triage::held_from_inbox(msg)
                    && !self.held.iter().any(|x| x.prompt_id == h.prompt_id)
                {
                    if h.fyi_by_rule() {
                        self.fyi.insert(h.prompt_id.clone());
                    }
                    if h.needs_person(super::presence::owner_name()) {
                        self.person.insert(h.prompt_id.clone());
                    }
                    self.held.push(h);
                }
            }
            // A read lowers needYou: a thread read (`wholeThread`) closes every open item of
            // that thread so far, an item read closes that item.
            READ_KIND => {
                let ids = msg.get("promptIds").and_then(Value::as_array);
                for id in ids.into_iter().flatten().filter_map(Value::as_str) {
                    self.open.remove(id);
                }
                if msg.get("wholeThread").and_then(Value::as_bool) == Some(true)
                    && let Some(thread) = msg.get("threadId").and_then(Value::as_str)
                {
                    self.open.retain(|_, t| t != thread);
                }
            }
            triage::GRANT_KIND => self.grants.apply(msg),
            triage::RECORD_KIND => {
                let done: BTreeSet<String> = triage::triaged_ids(msg).collect();
                if !done.is_empty() {
                    self.held.retain(|h| !done.contains(&h.prompt_id));
                }
                let fyi: BTreeSet<String> =
                    done.iter().filter(|id| self.fyi.remove(*id)).cloned().collect();
                if let Some(d) = msg.get("digestDelivered").and_then(Value::as_str) {
                    self.owed.remove(d);
                    self.delivered.insert(d.to_owned());
                }
                // Owed digests that waited behind a busy recipient, merged into one.
                if let Some(into) = msg.get("into").and_then(Value::as_str) {
                    let from = msg.get("coalesced").and_then(Value::as_array);
                    let ids = from.into_iter().flatten().filter_map(Value::as_str);
                    for id in ids.filter(|id| *id != into) {
                        let lines = self.owed.remove(id).unwrap_or_default();
                        self.delivered.insert(id.to_owned());
                        if !self.delivered.contains(into) {
                            self.owed.entry(into.to_owned()).or_default().extend(lines);
                        }
                    }
                }
                // Owner items whose owner lost its authorization before delivery: told here.
                let redirected = msg.get("redirected").and_then(Value::as_array);
                for r in redirected.into_iter().flatten() {
                    let s = |k: &str| r.get(k).and_then(Value::as_str).map(str::to_owned);
                    if let (Some(id), Some(thread)) = (s("promptId"), s("threadId")) {
                        self.open.insert(id, thread);
                    }
                }
                let Some(d) = msg.get("digestPromptId").and_then(Value::as_str) else { return };
                let recipient = msg.get("recipient").and_then(Value::as_str).unwrap_or_default();
                self.told.read_record(recipient, msg, at);
                for line in triage::record_lines(msg) {
                    if line.category == triage::Category::NeedsThisSession
                        && line.repeat_of.is_none()
                        && !fyi.contains(&line.prompt_id)
                    {
                        self.open.insert(line.prompt_id.clone(), line.thread_id.clone());
                    }
                    if !self.delivered.contains(d) {
                        let owed = self.owed.entry(d.to_owned()).or_default();
                        owed.insert(line.prompt_id.clone(), line);
                    }
                }
            }
            _ => {}
        }
    }
}
