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

/// Standing cooldown for a harness whose small-model completion cannot succeed until the user
/// installs/signs in/configures it (unsupported recipe, missing binary, signed out, unknown).
pub(crate) const STANDING_MODEL_COOLDOWN: Duration = Duration::from_secs(15 * 60);
/// Initial shared per-harness cooldown after a transient small-model outage (timeout, 5xx, CLI
/// failure), preventing a startup stampede across many held chats on the same broken harness.
pub(crate) const TRANSIENT_MODEL_COOLDOWN: Duration = Duration::from_secs(30);
/// Cap on the shared per-harness transient outage cooldown.
pub(crate) const MAX_TRANSIENT_MODEL_COOLDOWN: Duration = Duration::from_secs(5 * 60);

#[derive(Clone, Copy)]
struct ModelCooldown {
    failures: u32,
    standing: bool,
    until: std::time::Instant,
    reason: &'static str,
}

static MODEL_COOLDOWN: LazyLock<Mutex<HashMap<BackoffKey, ModelCooldown>>> =
    LazyLock::new(Default::default);

/// Whether a headless small-model completion error is standing (retrying immediately will not
/// help until the harness is installed, signed in, or configured).
pub(crate) fn is_standing_complete_error(err: &crate::complete::CompleteError) -> bool {
    matches!(
        err,
        crate::complete::CompleteError::UnknownHarness(_)
            | crate::complete::CompleteError::Unsupported { .. }
            | crate::complete::CompleteError::NotInstalled { .. }
            | crate::complete::CompleteError::SignedOut { .. }
    )
}

/// Shared cooldown duration for `failures` consecutive small-model failures on one harness.
pub(crate) fn model_cooldown_duration(failures: u32, standing: bool) -> Duration {
    if standing {
        STANDING_MODEL_COOLDOWN
    } else {
        let shift = failures.saturating_sub(1).min(10);
        TRANSIENT_MODEL_COOLDOWN.saturating_mul(1u32 << shift).min(MAX_TRANSIENT_MODEL_COOLDOWN)
    }
}

fn model_key(hub: &Hub, harness: Option<&str>) -> BackoffKey {
    (hub as *const Hub as usize, harness.unwrap_or("").to_owned())
}

pub(super) fn model_cooldown_get(
    hub: &Hub,
    harness: Option<&str>,
    now: std::time::Instant,
) -> Option<(Duration, bool, &'static str)> {
    let mut map = MODEL_COOLDOWN.lock().unwrap_or_else(|e| e.into_inner());
    let k = model_key(hub, harness);
    let entry = *map.get(&k)?;
    match entry.until.checked_duration_since(now) {
        Some(rem) if !rem.is_zero() => Some((rem, entry.standing, entry.reason)),
        _ => {
            map.remove(&k);
            None
        }
    }
}

pub(super) fn model_cooldown_is_standing(
    hub: &Hub,
    harness: Option<&str>,
    now: std::time::Instant,
) -> bool {
    model_cooldown_get(hub, harness, now).is_some_and(|(_, standing, _)| standing)
}

pub(super) fn model_cooldown_record(
    hub: &Hub,
    harness: Option<&str>,
    err: &crate::complete::CompleteError,
    now: std::time::Instant,
) -> (Duration, bool) {
    let standing = is_standing_complete_error(err);
    let mut map = MODEL_COOLDOWN.lock().unwrap_or_else(|e| e.into_inner());
    let k = model_key(hub, harness);
    let prev = map.get(&k).map_or(0, |e| e.failures);
    let failures = prev.saturating_add(1);
    let wait = model_cooldown_duration(failures, standing);
    map.insert(k, ModelCooldown { failures, standing, until: now + wait, reason: err.reason() });
    (wait, standing)
}

pub(super) fn model_cooldown_clear(hub: &Hub, harness: Option<&str>) {
    MODEL_COOLDOWN.lock().unwrap_or_else(|e| e.into_inner()).remove(&model_key(hub, harness));
}

/// Whether `session` is watched in read-only mode (no writable terminal binding and no matching
/// bridge tag), mirroring `Hub::bridged_prompt` so surge triage skips LLM work for chats that
/// would refuse every digest with `watch.read_only`.
pub(super) fn watch_is_read_only(hub: &Hub, session: &Session) -> bool {
    let (watching, agent_session_id, bridge_tag) = session.read_meta(|m| {
        (
            m.watching.clone(),
            m.agent_session_id.clone(),
            m.tags.get("bridge").map(|t| t.value.clone()),
        )
    });
    let Some(watching) = watching else { return false };
    let family = watching.family.as_str();
    if family != "claude" && family != "codex" {
        return true;
    }
    if agent_session_id.is_none() {
        return true;
    }
    let has_terminal = watching.terminal.is_some() && hub.terminal_chat_writable();
    let has_bridge = bridge_tag.as_deref() == Some(family);
    !has_terminal && !has_bridge
}

/// Whether `session` cannot currently accept surge digests (closing, moved, held/stopped, or
/// watched read-only). Held messages stay preserved in the journal until the hold is lifted or
/// the watched chat is taken over.
pub(super) fn recipient_paused(hub: &Hub, session: &Session) -> bool {
    super::super::queue::closing(session)
        || session.read_meta(|m| m.moved_to.is_some())
        || hub.session_held(session)
        || watch_is_read_only(hub, session)
}

/// Whether a digest delivery error came from a non-deliverable recipient state where retrying
/// immediately will only repeat the refusal (e.g. a race into `watch.read_only`, `session_held`,
/// `session.closing`, or `transfer.moved`).
pub(crate) fn is_non_deliverable_error(err: &RpcError) -> bool {
    if let Some(data) = err.data.as_ref() {
        if matches!(
            data.get("reason").and_then(Value::as_str),
            Some("watch.read_only" | "session_held" | "session.closing")
        ) || data.get("movedTo").is_some()
        {
            return true;
        }
    }
    err.message.starts_with("transfer.moved:")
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
