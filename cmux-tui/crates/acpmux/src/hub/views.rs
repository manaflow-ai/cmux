//! Part of `Hub`; see `hub/mod.rs`.

use super::*;
use cmux_json::JsonSet as _;

mod host_build;
mod host_load;
mod reserve_shadow;
mod update_turns;

pub(crate) use host_build::{
    host_build_differs, live_host_build, other_build_host_line, other_build_hosts_line,
};

/// Subagent count changed (`hub/tap.rs`); watchers hear `_acpmux/session_changed`.
pub const SUBAGENTS_RUNNING: &str = "subagents_running";

/// Max named in `subagentNames`.
pub const SUBAGENT_NAMES: usize = 5;

/// What a session runs below its turn now, as its summary says it.
#[derive(Debug, PartialEq)]
pub(crate) struct RunningWork {
    /// Its subagents that run now, at any depth (`SubagentTree::running_now`).
    pub subagents: usize,
    /// Oldest [`SUBAGENT_NAMES`] labels.
    pub names: Vec<String>,
    /// Its background commands that run now (`processes.rs`).
    pub commands: usize,
}

/// Without a running turn (`turn_runs` false) only background subagents run.
pub(crate) fn running_work(session: &Session, turn_runs: bool, commands: usize) -> RunningWork {
    let tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
    let running = tree.running_now(turn_runs);
    let names = running
        .iter()
        .filter_map(|(_, label)| label.map(str::to_owned))
        .take(SUBAGENT_NAMES)
        .collect();
    RunningWork { subagents: running.len(), names, commands }
}

/// A peer's summary as a census row (`Hub::session_list_summary`): no inventory, no time
/// breakdown, and a long title cut (`TITLE_CHARS`), including in rows supplied by older peers.
/// A packed row cuts the same with no parse (`PeerRow::changed_text`).
/// A peer on an older acpmux lists `timeBreakdown` in every row once a chat's Session Info read
/// it: 6.5 MB of a 38 MB list of 10,790 rows, up to 78 KB a row, which every agent page held and
/// parsed again on each change (Leo, 2026-11-18: "typing in the composer still slow"). Only the
/// chat's own pane reads it, from its attach and its attached `session_changed`, which keep it.
pub(crate) fn without_summary_tools(mut summary: Value) -> Value {
    if let Some(row) = summary.as_object_mut() {
        row.remove("tools");
        row.remove("toolsMutable");
        row.remove(CENSUS_LEAVES_OUT);
        if let Some(Value::String(title)) = row.get_mut("title") {
            *title = summary_title(title);
        }
    }
    // A census row's composer status: the whole one rides only with tools.
    census_composer_status(&mut summary);
    summary
}

/// Detail-only; census rows omit it (`hub/time_breakdown.rs`).
pub(crate) const CENSUS_LEAVES_OUT: &str = "timeBreakdown";

/// Harnesses may title a chat with its whole first prompt: 3,700 rows of 4 KB overflowed a
/// message (2026-10-30). List and `session_changed` rows cut alike; info and attach keep it all.
const TITLE_CHARS: usize = 200;

/// Cut to [`TITLE_CHARS`] via [`masked_cut`], so a secret the cut splits is masked whole
/// (`peer_text.rs`).
pub(super) fn summary_title(title: &str) -> String {
    if title.chars().nth(TITLE_CHARS).is_none() {
        title.to_owned()
    } else {
        masked_cut(title, TITLE_CHARS)
    }
}

pub use crate::meta_fields::SPAWNED_BY_TAG;
const COORDINATOR_PARENT_TAG: &str = "mux.parent";

/// Direct parent, by `lineage_of`'s precedence, without the root walk.
fn activity_parent(m: &SessionMeta) -> Option<&str> {
    m.lineage
        .as_ref()
        .map(|l| l.parent.as_str())
        .or_else(|| m.subsession.as_ref().map(|s| s.started_by.as_str()))
        .or_else(|| live_activity_tag(m, SPAWNED_BY_TAG, crate::store::now_ms()))
}

/// For `Hub::cached_closed_summary`.
pub(crate) fn activity_parent_id(m: &SessionMeta) -> Option<&str> {
    activity_parent(m)
}

/// When the first of `m`'s tags that has not expired by `now` expires.
pub(super) fn next_tag_expiry(m: &SessionMeta, now: u64) -> Option<u64> {
    m.tags.values().filter_map(|tag| tag.expires_at).filter(|at| *at > now).min()
}

/// Hash of what other summaries read of `m`: listed-parent inputs ([`Hub::spawned_by`]) and
/// the [`Hub::lineage_of`] step. A change marks all cached closed rows stale (`meta_save.rs`).
pub(super) fn parent_print_of(m: &SessionMeta) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut hash = std::collections::hash_map::DefaultHasher::new();
    m.lineage.as_ref().map(|l| (&l.parent, &l.root)).hash(&mut hash);
    m.subsession.as_ref().map(|l| &l.started_by).hash(&mut hash);
    for key in [SPAWNED_BY_TAG, "archived"] {
        m.tags.get(key).map(|tag| (&tag.value, tag.expires_at)).hash(&mut hash);
    }
    hash.finish()
}

fn live_activity_tag<'a>(m: &'a SessionMeta, key: &str, at: u64) -> Option<&'a str> {
    let tag = m.tags.get(key)?;
    tag.expires_at.is_none_or(|expires| expires > at).then_some(tag.value.as_str())
}

/// Agent-started: must be opened before a sidebar row shows it. `parent`/`spawnedBy` cover
/// all daemons; raw tags cover gone parents and pre-lineage children.
fn sidebar_requires_open(summary: &Value) -> bool {
    let nonempty = |value: Option<&Value>| {
        value.and_then(Value::as_str).is_some_and(|value| !value.is_empty())
    };
    let tags = summary.get("tags");
    nonempty(summary.get("parent"))
        || nonempty(summary.get("spawnedBy"))
        || nonempty(tags.and_then(|tags| tags.get(SPAWNED_BY_TAG)))
        || nonempty(tags.and_then(|tags| tags.get(COORDINATOR_PARENT_TAG)))
        || nonempty(tags.and_then(|tags| tags.get(super::lane_reports::TAG)))
}

/// The session's status dot, decided once so every client draws the same (cx-zlox). First
/// match wins:
///
/// - `input`: a permission or question waits, here or in an open sub-session
///   (`subsessionsWaiting`, `asks_below.rs`).
/// - `working`: a turn runs.
/// - `failed`: last turn failed (even if the agent exited), nothing started since runs.
/// - `lost`: agent gone (`disconnected`, peer `unreachable`), last turn unanswered.
/// - `working`: work started runs past the last turn (`subagentsWorkingSince`, `work_below.rs`),
///   unless the peer is unreachable (manaflow-ai/cmux#25230); also a background command
///   (`commandsRunning`, manaflow-ai/cmux#32727), dot only, not unread mark or end notice.
/// - `done`: the last turn answered; seen-ness is per client.
/// - null: no turn yet, cancelled, closed.
///
/// A peer `unreachable` mid-turn or with a question waiting, or `disconnected` before
/// `lastTurn` recorded, is `lost`. Reads only the summary, so a later `status` change
/// re-decides it.
/// Work below (`subagentsWorkingSince`) began after the last turn ended, or it has no end.
fn works_since_last_turn(summary: &Value) -> bool {
    let Some(since) = summary["subagentsWorkingSince"].as_u64() else { return false };
    summary["lastTurn"]["endedAt"].as_u64().is_none_or(|ended| since >= ended)
}

pub fn status_indicator(summary: &Value) -> Option<&'static str> {
    let status = summary["status"].as_str().unwrap_or_default();
    let last = summary["lastTurn"]["status"].as_str();
    let answered = last == Some("completed");
    // A later clean turn (`background_turn.rs`) clears `failed`/`lost`.
    let recovered =
        summary.get("lastTurn").and_then(|last| last.get("recoveredAt")).is_some_and(Value::is_u64);
    let pending = summary["pendingPermissions"].as_u64().unwrap_or(0) > 0;
    match status {
        "closed" => None,
        "unreachable" if pending || !summary["turn"].is_null() => Some("lost"),
        "disconnected" if !summary["turn"].is_null() => Some("lost"),
        _ if crate::session_liveness::sandbox_failed(summary) => Some("failed"),
        "waiting" => Some("input"),
        _ if pending => Some("input"),
        _ if summary["subsessionsWaiting"].as_u64().unwrap_or(0) > 0 => Some("input"),
        "running" => Some("working"),
        _ if crate::session_liveness::blocked(summary) => Some("failed"),
        // acpmux resumes it (`row_last_turn`).
        _ if last == Some("capacity") => Some("working"),
        // Newer work or a clean turn (`recoveredAt`) clears the failure (Leo, 2026-11-27: "this
        // isn't leaving the tab icon even after you're not erroring anymore").
        _ if last == Some("failed") && !recovered && !works_since_last_turn(summary) => {
            Some("failed")
        }
        "disconnected" | "unreachable" if last.is_some() && !answered && !recovered => Some("lost"),
        "unreachable" => answered.then_some("done"),
        _ if summary["subagentsWorkingSince"].is_u64() => Some("working"),
        _ if summary["commandsRunning"].as_u64().unwrap_or(0) > 0 => Some("working"),
        _ if answered => Some("done"),
        _ => None,
    }
}

/// `lastTurn` keys; `detail` names why unanswered (`outcome_unknown`).
pub(super) const LAST_TURN_KEYS: [&str; 11] = [
    "turnId",
    "promptId",
    "status",
    "stopReason",
    "errorText",
    "errorSource",
    "errorCode",
    "detail",
    "errorKind",
    "recovery",
    "details",
];

impl Hub {
    /// Ends a turn whose outcome no one heard (`outcome_unknown`: daemon restart, lost prompt);
    /// `lastTurn` is recorded first.
    pub(super) fn append_unknown_outcome(&self, session: &Session, result: Value) {
        self.record_last_turn(session, &result);
        self.append(session, "mux", "turn_result", result);
    }
}

/// The session's lane (cx-v9k2f): a coordinator's at-a-glance state, from the summary.
///
/// - `working` since its turn started, or its subagents work past it.
/// - `input`: a permission or question waits.
/// - `failed` since its last turn ended, with its error ("Credit balance too low" is not idle).
/// - `lost`: agent gone without an answer; mid-turn, since it went, no error.
/// - `idle` since its last turn ended, or creation.
///
/// Waiting reads `inputSince`, so later records or drafts don't move it. `step` (hq#2509,
/// `lane_step`), `title` (else latest prompt), error and running `activity` (`hub/activity.rs`)
/// are masked (`secret_scan`); other summary fields stay raw until a peer
/// (`server/peer_text.rs`). `stalledSince`: when a working turn stalled.
///
/// `{state, since, error, step, title, stalledSince, requiresOpen}`; null for a closed session.
pub fn lane(summary: &Value) -> Value {
    if summary["status"] == "closed" {
        return Value::Null;
    }
    let updated = summary["updatedAt"].as_u64();
    let in_turn = !summary["turn"].is_null();
    // Pre-`lastTurn` save with turns.
    let made = if summary["turnCount"].as_u64() > Some(0) {
        updated
    } else {
        summary["createdAt"].as_u64()
    };
    let ended = summary["lastTurn"]["endedAt"].as_u64().or(made);
    let (state, since) = match status_indicator(summary) {
        // Its own turn's start, else since its subagents work on past the last one.
        Some("working") => (
            "working",
            summary["turn"]["startedAt"]
                .as_u64()
                .or(summary["subagentsWorkingSince"].as_u64())
                .or_else(|| {
                    (summary["lastTurn"]["status"] == "capacity")
                        .then(|| summary["lastTurn"]["endedAt"].as_u64())
                        .flatten()
                }),
        ),
        Some("input") => (
            "input",
            summary["inputSince"]
                .as_u64()
                .or(summary["subsessionsWaitingSince"].as_u64())
                .or(updated),
        ),
        Some("failed") => ("failed", ended),
        Some("lost") if in_turn => ("lost", updated),
        Some("lost") => ("lost", summary["lastTurn"]["endedAt"].as_u64().or(updated)),
        _ => ("idle", ended),
    };
    let error = match state {
        "failed" => crate::session_liveness::failure_error(summary),
        "lost" if !in_turn => summary["lastTurn"]["errorText"].clone(),
        _ => Value::Null,
    };
    let error = error.as_str().map_or(Value::Null, |e| Value::String(masked_error(e)));
    let stalled =
        if state == "working" { summary["turn"]["stalledSince"].clone() } else { Value::Null };
    json!({"state": state, "since": since, "error": error, "step": lane_step(summary),
           "title": lane_title(summary), "stalledSince": stalled,
           "requiresOpen": sidebar_requires_open(summary)})
}

/// Running prompt, else last reply line; masked before cut. Null if neither or the
/// person spoke last.
fn lane_step(summary: &Value) -> Value {
    // Capacity wait: "paused for capacity, resumes ~22:41Z", not a raw 529.
    if let Some(line) = super::capacity_wait::paused_line(&summary["capacityWait"]) {
        return Value::String(line);
    }
    let reply = || {
        (summary["lastMessage"]["role"] == "agent")
            .then(|| summary["lastMessage"]["text"].as_str())
            .flatten()
    };
    let line = summary["turn"]["prompt"].as_str().or_else(reply).map(masked_line);
    line.filter(|l| !l.is_empty()).map_or(Value::Null, Value::String)
}

/// Title, else latest prompt, masked and cut like the step.
fn lane_title(summary: &Value) -> Value {
    let title = summary["title"].as_str().filter(|t| !t.trim().is_empty());
    let line = title.or_else(|| summary["lastPrompt"].as_str()).map(masked_line);
    line.filter(|l| !l.is_empty()).map_or(Value::Null, Value::String)
}

/// `text` folded to one line, masked and cut to `LANE_STEP_CHARS`.
fn masked_line(text: &str) -> String {
    masked_cut(text, LANE_STEP_CHARS)
}

/// Folded, masked, cut to `max`. Only the head is scanned (logs can be MBs), cut after folding
/// and masked before cutting, so no secret's head is left unmasked.
fn masked_cut(text: &str, max: usize) -> String {
    let (mut head, mut chars) = (String::new(), 0);
    for word in text.split_whitespace() {
        if chars > 0 {
            head.push(' ');
            chars += 1;
        }
        let taken: String = word.chars().take(LANE_SCAN_CHARS.saturating_sub(chars)).collect();
        chars += taken.chars().count();
        head.push_str(&taken);
        if chars >= LANE_SCAN_CHARS {
            break;
        }
    }
    super::session::short_text(&crate::secret_scan::mask(&head), max)
}

/// Masked, lines kept; only the head is scanned, cut well inside it so secrets mask whole.
fn masked_error(text: &str) -> String {
    if text.chars().nth(LANE_ERROR_CHARS).is_none() {
        return crate::secret_scan::mask(text);
    }
    let head: String = text.chars().take(LANE_SCAN_CHARS).collect();
    let mut error: String =
        crate::secret_scan::mask(&head).chars().take(LANE_ERROR_CHARS).collect();
    error.push('…');
    error
}

/// How long a lane's error may be.
const LANE_ERROR_CHARS: usize = 3072;
/// How long a lane's step may be; the row clips it to its width anyway.
const LANE_STEP_CHARS: usize = 240;
/// Far past the cut, so a straddling secret masks whole.
const LANE_SCAN_CHARS: usize = 4096;

/// Sets `indicator` and lane; a non-object is left alone.
pub fn decide(summary: &mut Value) {
    let indicator = status_indicator(summary).map_or(Value::Null, Value::from);
    summary.set("indicator", indicator);
    let lane = lane(summary);
    summary.set("lane", lane);
    super::session_state::set(summary, crate::store::now_ms());
}

/// Bounded reads (`protocol/composer_status.rs`). `whole` with tools; else the census form,
/// omitted when empty.
pub(crate) fn set_composer_status(summary: &mut Value, whole: bool) {
    use crate::protocol::composer_status::{SessionFacts, census, composer_status};
    if !summary.is_object() {
        return;
    }
    let status = composer_status(&SessionFacts::from_summary(summary));
    let status = if whole { Some(status) } else { census(status) };
    put_composer_status(summary, status);
}

/// Census form of the row's whole one.
fn census_composer_status(row: &mut Value) {
    use crate::protocol::composer_status::{ComposerStatus, census};
    let Some(value) = row.get("composerStatus").filter(|v| !v.is_null()) else { return };
    let status = <ComposerStatus as serde::Deserialize>::deserialize(value).ok().and_then(census);
    put_composer_status(row, status);
}

fn put_composer_status(
    summary: &mut Value,
    status: Option<crate::protocol::composer_status::ComposerStatus>,
) {
    let Some(row) = summary.as_object_mut() else { return };
    match status.and_then(|status| serde_json::to_value(status).ok()) {
        Some(value) => {
            row.insert("composerStatus".to_owned(), value);
        }
        None => {
            row.remove("composerStatus");
        }
    }
}

/// Last worded reply line, else the unanswered prompt; null before any.
fn last_message(m: &SessionMeta) -> Option<crate::protocol::session::LastMessage> {
    use crate::protocol::session::{LastMessage, MessageRole};
    let reply = m
        .preview
        .as_deref()
        .and_then(|p| p.lines().rev().find(|l| l.chars().any(char::is_alphanumeric)));
    if let Some(line) = reply {
        return Some(LastMessage { role: MessageRole::Agent, text: short_text(line, 160) });
    }
    m.last_prompt
        .as_deref()
        .filter(|p| !p.trim().is_empty())
        .map(|prompt| LastMessage { role: MessageRole::User, text: short_text(prompt, 160) })
}

/// `policy` is acpmux's (session's or `default_policy`), comparable across harnesses; the
/// mode is only in `detail`. No isolation or sandbox is claimed.
pub(super) fn enforcement(m: &SessionMeta, default_policy: Option<PermissionPolicy>) -> Value {
    let policy = m
        .permission_policy
        .clone()
        .or_else(|| default_policy.map(|p| p.to_string()))
        .unwrap_or_else(|| "unknown".into());
    let mode = m.modes.as_ref().and_then(|x| x.get("currentModeId")).and_then(Value::as_str);
    let harness = m.family.as_deref().unwrap_or(&m.harness);
    json!({
        "policy": policy,
        "label": "native_policy",
        "isolation": "unverified",
        "detail": format!(
            "{harness} mode {}; acpmux policy {policy}{}; host isolation unverified",
            mode.unwrap_or("unknown"),
            if m.permission_policy.is_none() { " (the daemon default)" } else { "" }
        ),
    })
}

impl Hub {
    // ------------------------------------------------------------- views

    /// Default policy unknown only mid config write.
    pub(super) fn session_enforcement(&self, m: &SessionMeta) -> Value {
        enforcement(m, self.config.try_read().ok().map(|c| c.permission_policy))
    }

    /// The chat-list fold parent (`spawnedBy`): lineage parent (`lineage.rs`), else an older
    /// client's `spawnedBy` tag (`ACPMUX_SESSION_ID`). Kept only if listed here and a root: one
    /// level, so tag loops or unseen parents never hide a chat. `parent` is the tree.
    pub fn spawned_by(&self, m: &SessionMeta) -> Option<String> {
        self.listed_parent(&m.id, activity_parent(m)?.to_owned())
    }

    /// Reads only the direct parent; drops the child's lock before the lookup.
    pub(crate) fn spawned_by_session(&self, session: &Session) -> Option<String> {
        let parent = session.read_meta(|m| activity_parent(m).map(str::to_owned))?;
        self.listed_parent(&session.id, parent)
    }

    fn listed_parent(&self, id: &str, parent: String) -> Option<String> {
        if parent == id {
            return None;
        }
        let session = self.session_get(&parent)?;
        let listed = session.read_meta(|m| {
            let at = crate::store::now_ms();
            m.lineage.is_none()
                && m.subsession.is_none()
                && live_activity_tag(m, SPAWNED_BY_TAG, at).is_none()
                && live_activity_tag(m, "archived", at).is_none()
        });
        listed.then_some(parent)
    }

    pub fn session_summary(&self, session: &Session) -> Value {
        self.summary_with_tools(session, true, None)
    }

    /// Row for the post-record `session_changed`; breakdown only when owed
    /// (`time_breakdown::State::row_snapshot`).
    pub(crate) fn session_change_summary(&self, session: &Session, seq: u64) -> Value {
        self.summary_with_tools(session, true, Some(seq))
    }

    /// Off-request, one at a time: restores `time_breakdown::FILE` and folds later records,
    /// never the whole log ([`Self::start_time_breakdown_backfill`]).
    fn start_time_breakdown_seed(&self, session: &Session) {
        self.spawn_time_breakdown_seed(session, false);
    }

    /// Whole-journal fold for a chat with no saved copy; only on turn end, never open. Saves
    /// the copy, so it runs once.
    pub(super) fn start_time_breakdown_backfill(&self, session: &Session) {
        if self.store.session_path(&session.id).is_some() {
            self.spawn_time_breakdown_seed(session, true);
        }
    }

    fn spawn_time_breakdown_seed(&self, session: &Session, backfill: bool) {
        {
            let mut state = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
            if state.initialized {
                return;
            }
            // Backfill asks are kept for the running seed (`seed_time_breakdown`).
            if state.seeding {
                state.backfill_asked |= backfill;
                return;
            }
            state.seeding = true;
        }
        let (Some(hub), Ok(runtime)) = (
            self.hub_ref.get().and_then(std::sync::Weak::upgrade),
            tokio::runtime::Handle::try_current(),
        ) else {
            let mut state = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
            state.seeding = false;
            state.backfill_asked = false;
            return;
        };
        let id = session.id.clone();
        runtime.spawn_blocking(move || {
            let session = hub.session_get(&id);
            // Gone meanwhile (purged): nothing to seed.
            if let Some(session) = session {
                hub.seed_time_breakdown(&session, backfill);
            }
        });
    }

    #[cfg(test)]
    pub(crate) fn seed_time_breakdown_for_test(&self, session: &Session) {
        self.seed_time_breakdown(session, false);
    }

    /// For tests waiting out an attach's seed.
    #[cfg(test)]
    pub(crate) fn time_breakdown_seeding_for_test(&self, session: &Session) -> bool {
        session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner()).seeding
    }

    /// Restores the saved copy, folds records past it, then keeps the reducer current at the
    /// append seam. The whole log is folded only with `backfill` (or no store files), never on
    /// open. Only the tail read takes the append lock, so no record counts twice.
    ///
    /// `seeding` clears under the breakdown's lock after reading `backfill_asked`, so a turn-end
    /// ask is never lost to ordering (review of #42481, F2).
    pub(super) fn seed_time_breakdown(&self, session: &Session, backfill: bool) {
        let mut backfill = backfill;
        loop {
            self.seed_time_breakdown_once(session, backfill);
            let mut state = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
            // Asked meanwhile: rerun as backfill, bounded by turn ends.
            if std::mem::take(&mut state.backfill_asked) && !state.initialized {
                backfill = true;
                continue;
            }
            state.seeding = false;
            return;
        }
    }

    fn seed_time_breakdown_once(&self, session: &Session, backfill: bool) {
        use crate::hub::time_breakdown::{FILE, SAVE_EVERY, State};
        let path = self.store.session_path(&session.id).map(|dir| dir.join(FILE));
        // Only picks the read direction: meta can lag the log, so it never decides copy use.
        let last = session.read_meta(|m| m.last_seq);
        let mut seeded = None;
        if let Some(mut copy) = path
            .as_ref()
            .and_then(|path| std::fs::read(path).ok())
            .and_then(|bytes| State::restore(&bytes))
        {
            // A few records past the copy are read back from the log's end, many forward.
            let few = copy.last_seq() > 0 && last.saturating_sub(copy.last_seq()) <= SAVE_EVERY * 4;
            match self.fold_past(session, &mut copy, few) {
                // The log holds the record the copy ends at: it is this log's copy.
                Ok(true) => seeded = Some(copy),
                // Copy past the log's end: unused (review of #42481, F1).
                Ok(false) => {}
                Err(_) => return,
            }
        }
        let mut seeded = match seeded {
            Some(state) => state,
            None if backfill || path.is_none() => {
                let mut state = State::default();
                if self.fold_past(session, &mut state, false).is_err() {
                    return;
                }
                state
            }
            None => return,
        };
        let from = seeded.saved_seq;
        let _append = session.append_lock.lock().unwrap_or_else(|e| e.into_inner());
        let tail = self.fold_past(session, &mut seeded, true);
        let mut state = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
        let installed = tail.is_ok() && !state.initialized;
        let mut save = None;
        if installed {
            seeded.initialized = true;
            // Save if log-folded or SAVE_EVERY past; the seam saves after.
            if from == 0 || seeded.last_seq() >= from + SAVE_EVERY {
                save = seeded.save();
                seeded.saved_seq = seeded.last_seq();
            }
            // The flags are the running seed's, not the fold's.
            seeded.seeding = state.seeding;
            seeded.backfill_asked = state.backfill_asked;
            *state = seeded;
        }
        drop(state);
        drop(_append);
        if let (Some(path), Some((bytes, seq))) = (path, save) {
            self.write_time_breakdown(session, &path, &bytes, seq);
        }
        // Push it to pane and row now.
        if installed {
            self.row_notice(session, "time_breakdown");
        }
    }

    /// Folds records past `seed`; returns whether the log holds `seed`'s end record (proving the
    /// copy is its own). `back` reads backwards, costing only those records.
    fn fold_past(
        &self,
        session: &Session,
        seed: &mut crate::hub::time_breakdown::State,
        back: bool,
    ) -> anyhow::Result<bool> {
        let after = seed.last_seq();
        // From the record the fold ends at, one more than it needs: `record` skips it.
        let from = after.saturating_sub(1);
        let mut holds = after == 0;
        if back && after > 0 {
            let mut past = Vec::new();
            self.store.scan_back(&session.id, from, u64::MAX, &|_, _| false, &mut |record| {
                past.push(record);
                true
            })?;
            for record in past.iter().rev() {
                holds |= record.seq == after;
                seed.record(record);
            }
            return Ok(holds);
        }
        self.store.scan(&session.id, from, &mut |record| {
            holds |= record.seq == after;
            seed.record(&record);
            true
        })?;
        Ok(holds)
    }

    /// Saves the fold beside the chat's log; a cache, so failure only costs a refold.
    ///
    /// Writes under the breakdown's lock, which a purge takes (`turns.rs` `kill_held`), so a
    /// purged chat's fold never lands in a new same-id chat's folder (review of #42481, F3).
    /// Callers must not hold that lock.
    pub(super) fn write_time_breakdown(
        &self,
        session: &Session,
        path: &std::path::Path,
        bytes: &[u8],
        seq: u64,
    ) {
        let _breakdown = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
        if session.purged.load(std::sync::atomic::Ordering::SeqCst) {
            tracing::debug!(session = %session.id, seq, "time breakdown not saved: chat purged");
            return;
        }
        match crate::config::write_atomic_unsynced(path, bytes) {
            Ok(()) => {
                tracing::debug!(session = %session.id, seq, "saved the time breakdown");
            }
            Err(e) => tracing::debug!(session = %session.id, "time breakdown not saved: {e:#}"),
        }
    }

    /// Only once seeded; rows never scan a journal or take the append lock.
    fn cached_time_breakdown(
        &self,
        session: &Session,
    ) -> Option<crate::hub::time_breakdown::TimeBreakdown> {
        let state = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
        state.initialized.then(|| state.snapshot(crate::store::now_ms()))
    }

    /// No inventory, cut title; info and attach keep both.
    pub(crate) fn session_list_summary(&self, session: &Session) -> Value {
        self.summary_with_tools(session, false, None)
    }

    /// Whether `fork_through.rs` and `fork.rs` fork this chat through any completed turn: its
    /// profile cuts a conversation at a turn (`config::turn_cut`), by kind, not by family name (a
    /// Claude Code profile named `claude-sr2` with that family is Claude Code too). None (unknown)
    /// while the configuration is being written: a config write emits session events under its
    /// lock, and a summary built then must not say false, which would take Fork and Edit off a
    /// Claude or Codex chat.
    pub(crate) fn forks_any_turn(&self, m: &crate::store::SessionMeta) -> Option<bool> {
        let cfg = self.config.try_read().ok()?;
        Some(cfg.profile(&m.harness).and_then(|p| crate::config::turn_cut(&m.harness, p)).is_some())
    }

    /// Equal inputs render equal rows (`render_row`, `live_rows.rs`).
    pub(crate) fn row_inputs(
        &self,
        session: &Session,
        with_tools: bool,
        change_row: Option<u64>,
    ) -> RowInputs {
        use crate::protocol::session::{
            QueuedImage, QueuedPromptSummary, SessionSummary, TurnSummary,
        };
        #[cfg(test)]
        self.summaries_built.fetch_add(1, Ordering::SeqCst);
        let m = session.meta();
        let waiting = self.waiting_on(session);
        let turn = session.turn();
        // acpmux's notice (`prompt_line::is_notice`).
        let notice = turn.as_ref().is_some_and(|t| t.notice);
        let lineage = self.lineage_of(&m);
        let stall_after = self.config.try_read().ok().and_then(|c| c.stalled_turn());
        let heard_at = session.last_model_at.load(Ordering::Relaxed);
        // After `turn`: a retry's turn that started since is seen there (`retry_row`).
        let (retry, retry_deciding) = self.retry_row(session, m.last_turn.as_ref());
        let loop_episode = if m.status == SessionStatus::Closed
            || turn.as_ref().is_none_or(|current| {
                session.stalled_counted.lock().unwrap_or_else(|e| e.into_inner()).as_deref()
                    != Some(current.turn_id.as_str())
            }) {
            None
        } else {
            session.loop_detector.lock().unwrap_or_else(|e| e.into_inner()).active().cloned()
        };
        // Schedules too; a tool loop stays a turn, see `loopEpisode`.
        let stuck =
            (m.status != SessionStatus::Closed).then(|| m.harness_failures.stuck()).flatten();
        let stopping = turn.as_ref().is_some_and(|t| {
            session.stopping.lock().unwrap_or_else(|e| e.into_inner()).as_deref()
                == Some(t.turn_id.as_str())
        });
        let summary = SessionSummary {
            session_id: m.id.clone(),
            name: m.name.clone(),
            handle: Some(m.spoken_handle().into_owned()),
            display_name: m.handle.clone().filter(|h| crate::session_handle::valid(h)),
            icon: m.icon.clone(),
            name_given: m.name_given,
            former_names: m.former_names.clone(),
            harness: m.harness.clone(),
            family: m.family.clone(),
            cwd: m.cwd.to_string_lossy().into_owned(),
            // A watched chat whose app exited reads disconnected (`app_exit.rs`).
            status: super::app_exit::row_status(session, m.status),
            // A Stop's turn that has not ended yet (`cancel.rs`): never read as running on.
            state: if stopping {
                "stopping".to_owned()
            } else if stuck.is_some() {
                "stuck".to_owned()
            } else {
                super::app_exit::row_status(session, m.status)
            },
            stuck_reason: stuck.map(|s| s.0),
            stuck_since: stuck.map(|s| s.1),
            stuck_error: stuck.map(|s| s.2.to_owned()),
            loop_episode: loop_episode.map(|episode| {
                crate::protocol::session::LoopEpisodeSummary {
                    episode_id: episode.episode_id,
                    since: episode.since,
                    count: episode.count,
                    diagnosis: episode.diagnosis,
                    hint: episode.hint,
                }
            }),
            harness_sandbox_failed: m.harness_sandbox.first_at,
            harness_sandbox_failing: m.harness_sandbox.failing,
            harness_sandbox_error: m.harness_sandbox.error.clone(),
            agent_session_id: m.agent_session_id.clone(),
            retired_agent_session_ids: m.retired_agent_session_ids.clone(),
            created_at: m.created_at,
            updated_at: m.updated_at,
            last_seq: m.last_seq,
            transcript_seq: m.transcript_seq,
            event_count: m.event_count,
            turn_count: m.turn_count,
            parent_id: m.parent_id.clone(),
            // Where a fork branched off its parent (the pane's < 1/2 > arrows, cx-ncc.61).
            fork_seq: m.fork_seq,
            forks_any_turn: self.forks_any_turn(&m),
            spawned_by: self.spawned_by(&m),
            parent: lineage.as_ref().map(|l| l.parent.clone()),
            root: lineage.as_ref().map_or_else(|| m.id.clone(), |l| l.root.clone()),
            spawn_tool_call_id: lineage.as_ref().and_then(|l| l.tool_call_id.clone()),
            created_by: m.created_by.clone(),
            pull_requests: m.pull_requests.clone(),
            taint: super::taint::letters(&m.taint),
            started_by: m.subsession.as_ref().map(|l| l.started_by.clone()),
            short_name: m.subsession.as_ref().map(|l| l.short_name.clone()),
            depth: lineage.as_ref().map_or(0, |l| l.depth),
            children: self.subsessions.open_count(&m.id),
            title: if with_tools { m.title.clone() } else { m.title.as_deref().map(summary_title) },
            title_source: m.title_source.clone(),
            last_prompt: m.last_prompt.clone(),
            preview: m.preview.as_deref().map(|p| short_text(p, 160)),
            last_message: last_message(&m),
            approved_plan: m.approved_plan.clone(),
            queued: session.queued(),
            // `set_composer_draft` holds updates.
            has_draft: m.composer_draft.as_deref().is_some_and(|d| !d.trim().is_empty()),
            pinned: m.pinned,
            // Background work no turn shows: an idle app update waits for it too.
            working_below: self.holds_work_below_read(session),
            residency: serde_json::to_value(self.residency_of(session, m.status)).ok(),
            // Failed turn: queue awaits a resume.
            queue_paused: session.queue_paused(),
            // A daemon start holds its queue until a person opens it (`protected_hold.rs`).
            person_hold: self.person_hold(session),
            // The account's rate limit holds every turn until the reset (`rate_hold.rs`).
            rate_limited_until: session.rate_hold.until(),
            // 6 failed turns; `acpmux retry` resumes.
            rate_limit_parked: session.rate_hold.parked(),
            // Its queued prompt waits for a run slot of its parent (`subsession_runs.rs`).
            waits_for_slot: self.waits_for_slot(&m),
            // Starting (`lifecycle.rs` `spawn_lock`) or start retry (`start_retry.rs`):
            // `stop_if_idle.rs` busy("starting").
            starting: session.spawn_lock.try_lock().is_err()
                || session.start_retry_waits.load(Ordering::SeqCst),
            // A launch credential only this daemon's memory holds (`credentials.rs`).
            credential_only_here: self.credential_only_here(session, &m),
            // Moving (`transfer_out.rs`); no prompt.
            moving: session.moving().is_some() && m.moved_to.is_none(),
            // Moved away for good (`transfer_out.rs` commit): where it runs now.
            moved_to: m.moved_to.clone(),
            // `watch.rs`: no prompt until taken over.
            watching: m.watching.as_ref().map(|w| w.family.clone()),
            // Takes `_meta.acpmux.steer` mid-turn; else waits/`interrupt`s.
            steering: session.steering.load(Ordering::SeqCst),
            // Ctrl-B moves its work: by the kind its harness started as (`processes.rs`).
            backgrounds_work: session.backgrounds_work.load(Ordering::SeqCst),
            turn: turn.map(|t| {
                let now = crate::store::now_ms();
                TurnSummary {
                    stalled_since: super::activity::stalled_since(
                        t.started_at,
                        heard_at,
                        t.doing.tool_in_flight(),
                        now,
                        stall_after,
                        t.doing.past_bound_since(now),
                    ),
                    started_at: t.started_at,
                    client: t.client,
                    // Another agent's message as its sender and words, not its envelope; masked.
                    prompt: t.masked_preview,
                    turn_id: t.turn_id,
                    prompt_id: t.prompt_id,
                    turn_seq: t.turn_seq,
                    wchan: t.doing.wchan_row(),
                    activity: t.doing.activity,
                }
            }),
            queue: session
                .queue()
                .into_iter()
                .map(|q| QueuedPromptSummary {
                    prompt_id: q.prompt_id,
                    turn_id: q.turn_id,
                    client: q.client,
                    prompt: q.preview,
                    queued_at: q.queued_at,
                    held: q.held,
                    awaiting_owner: q.awaiting_owner,
                    revision: q.revision,
                    // Stop holds it (`cancel.rs`) till a finished turn or resume.
                    held_by_stop: q.held
                        && (q.run.agent.is_some()
                            || super::inbox::is_notice(q.run.provenance.as_ref()))
                        && session.stop_hold.load(Ordering::SeqCst) != 0,
                    from_agent: q.run.agent.clone(),
                    // The sending session and its harness, as the daemon bound them.
                    from_session_id: crate::prompt_provenance::sender_of(q.run.provenance.as_ref())
                        .0,
                    from_harness: crate::prompt_provenance::sender_of(q.run.provenance.as_ref()).1,
                    class: q.run.class,
                    author: crate::author::listed(q.run.provenance.as_ref()),
                    subagent_retry: super::subagent_retry::listed(q.run.provenance.as_ref()),
                    provenance: super::digest::listed_provenance(
                        q.run.provenance.as_ref(),
                        q.run.agent.as_deref(),
                    ),
                    inbox_notice: q
                        .run
                        .provenance
                        .clone()
                        .filter(|p| super::inbox::is_notice(Some(p))),
                    origin: Some(super::queue_origin::of(
                        q.run.provenance.as_ref(),
                        q.run.agent.as_deref(),
                    )),
                    // By attachment id: `_acpmux/attachment` reads each back.
                    images: super::prompt_images::named_sourced(
                        &q.run.blocks,
                        q.run.display_parts.as_ref(),
                    )
                    .into_iter()
                    .map(|image| QueuedImage {
                        id: image["id"].as_str().unwrap_or_default().to_owned(),
                        mime_type: image["mimeType"].as_str().unwrap_or_default().to_owned(),
                        name: image["name"].as_str().map(str::to_owned),
                        source: image.get("source").cloned(),
                    })
                    .collect(),
                })
                .collect(),
            pending_permissions: session.pending_permissions().len() as u64,
            waiting_on: waiting.as_ref().map(|w| w.0.to_owned()),
            waiting_prompt: waiting.and_then(|w| w.1),
            // Since when it waits on the person (`lane`); null while it does not.
            input_since: match session.input_since.load(Ordering::SeqCst) {
                0 => None,
                since => Some(since),
            },
            current_mode_id: m
                .modes
                .as_ref()
                .and_then(|x| x.get("currentModeId"))
                .cloned()
                .unwrap_or(Value::Null),
            model: current_model(&m),
            effort: current_effort(&m).or_else(|| current_option(&m, "reasoning_effort")),
            pending_effort: super::start_defaults::pending_effort(session, &m),
            policy: m.permission_policy.clone(),
            enforcement: self.session_enforcement(&m),
            rules: m.permission_rules.is_some(),
            // `_acpmux/set_tools` (`hub/tools.rs`)
            tools: with_tools.then(|| m.tools.rows.iter().map(Into::into).collect()),
            tools_mutable: with_tools.then_some(m.tools.mutable),
            // Reported (cx-ncc.105), not from config.
            mcp_servers: crate::protocol::session::McpServerSummary::loaded(&m.tools.rows),
            tags: live_tags(&m),
            state_seq: session.state_seq.load(Ordering::SeqCst),
            unread: m.unread,
            unread_turns: m.unread_turns,
            seen_seq: m.seen_seq,
            last_return: m.last_return,
            // Capacity wait shows `capacity`.
            last_turn: super::auto_resume::row_last_turn(
                m.last_turn.as_ref(),
                retry.as_ref(),
                retry_deciding,
            ),
            // One calm capacity wait for every client to draw (`capacity_wait.rs`).
            capacity_wait: super::capacity_wait::of(
                m.last_turn.as_ref(),
                retry.as_ref(),
                retry_deciding,
                session.rate_hold.until(),
            ),
            // Retry state (`auto_resume.rs`).
            retry,
            retry_deciding,
            attached: session.attached.load(Ordering::SeqCst) as u64,
            // Some attached client shows the chat (`hub/seen.rs`).
            shown: self.shown(session),
            // Set from the summary's own fields by `decide`.
            indicator: None,
            lane: None,
            lifecycle_receipt: None,
            peer: None,
            // Last-read usage (`usage_view.rs`).
            usage_stats: self.usage_stats_of(session, &m),
            // A detail/attach read seeds this lazily; census rows never scan journals.
            time_breakdown: match (with_tools, change_row) {
                (false, _) => None,
                (true, None) => self.cached_time_breakdown(session),
                (true, Some(seq)) => session
                    .time_breakdown
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .row_snapshot(crate::store::now_ms(), seq),
            },
            // Set from the row's own fields below (`set_composer_status`).
            composer_status: None,
        };
        let receipt = SessionReceipt::new(
            LOCAL_HOST_ID,
            m.id.clone(),
            m.agent_session_id.clone(),
            self.started_at,
        );
        // Row keys in set order: equal inputs reuse `render_row`'s bytes (`live_rows.rs`).
        let mut extras: Vec<(&'static str, Value)> = Vec::with_capacity(24);
        extras.push(("qualifiedSessionId", Value::String(receipt.qualified_id())));
        extras.push(("sessionReceipt", receipt.to_value()));
        // Journal-end recovery start: owners restore a copy past it from here,
        // whatever `lastSeq` (#37284 at 8b5f3063, F2).
        if let Some(from) = m.recovered_after.filter(|from| *from < m.last_seq) {
            extras.push(("recoveredAfter", json!(from)));
        }
        // Branch now (`git_watch.rs`); null: detached/no repo.
        extras.push(("gitBranch", json!(self.git_branch_now(&m))));
        // `cold_archive.rs` preview: no log read.
        if let Some(cold) = &m.cold {
            extras.push(("coldArchive", json!(cold)));
        }
        // Auto mode (`auto_session/record.rs`) on every row: off ≠ no Auto.
        extras.push((
            "autoSession",
            crate::auto_session::record::AutoRecord::row_of(m.auto_session.as_ref()),
        ));
        // Close who/why/end (`close_why.rs`) for `ls --closed --json`.
        if m.status == SessionStatus::Closed
            && let Some(close) = &m.close
        {
            extras.push(("close", json!(close)));
        }
        if let Some(dirs) = super::additional_dirs::acp_value(&m) {
            extras.push((super::additional_dirs::FIELD, dirs));
        }
        // Since when work it started runs on past its own turn (`work_below.rs`).
        extras.push(("subagentsWorkingSince", json!(self.work_below_since(session))));
        // Bg tasks (`bg_tasks.rs`, `session-bg-facts-v1`) block rebalance.
        extras.push(("bgTasksRunning", json!(self.bg_running_count(session))));
        // Re-armable waits (`rearm.rs`, `session-bg-waits-v1`): all-wait sessions can move.
        extras.push(("bgWaits", json!(self.bg_waits(session))));
        // Held peer messages: `acpmux pending`.
        extras.push(("heldMessages", super::native_messaging::held_messages(session)));
        // `inbox.rs` "Deadlines": NOW reds a session past one, from one `ls`.
        let (overdue, due_at) = super::inbox::deadline_row(session, &m);
        extras.push(("inboxOverdue", json!(overdue)));
        extras.push(("inboxDueAt", json!(due_at)));
        // Asking sub-sessions (`asks_below.rs`).
        let waiting = self.subsessions_waiting(session);
        extras.push(("subsessionsWaiting", json!(waiting.map_or(0, |(count, _)| count))));
        extras.push(("subsessionsWaitingSince", json!(waiting.map(|(_, since)| since))));
        // Leo 2026-11-01: "this hover preview being able to see the # of associated
        // subagents and whatnot" (`running_work`).
        let turn_runs = summary.turn.is_some();
        let work = running_work(session, turn_runs, self.running_processes_read(session));
        extras.push(("subagentsRunning", json!(work.subagents)));
        extras.push(("subagentNames", json!(work.names)));
        // Its latest subagents, live and finished, and how many it started: the sidebar nests them
        // under the chat's row (`subagents_recent.rs`; Leo 2026-11-19: "the nested sessions").
        // A chat that never started one carries neither key, so its row costs what it did.
        {
            let tree = session.subagents.lock().unwrap_or_else(|e| e.into_inner());
            if tree.seen() > 0 {
                extras.push(("recentSubagents", json!(tree.recent(turn_runs))));
                extras.push(("subagentsSeen", json!(tree.seen())));
            }
        }
        extras.push(("commandsRunning", json!(work.commands)));
        // Host build differs: not hibernated since update (`views/host_build.rs`).
        let host_build = host_build::live_host_build(session);
        extras
            .push(("hostBuildDiffers", json!(host_build_differs(host_build.as_deref(), build()))));
        extras.push(("hostBuild", json!(host_build)));
        // Profile: own reason; route/credential/gateway/capacity/stale host: quiet
        // wait (`idle.rs`).
        let profile_pending = session
            .profile_respawn
            .load(Ordering::SeqCst)
            .then_some(super::profile_respawn::PROFILE_CHANGED);
        let quiet_pending =
            session.respawn_when_quiet.load(Ordering::SeqCst).then_some("restart when quiet");
        extras.push(("respawnPending", json!(profile_pending.or(quiet_pending))));
        // Broken usage rules (`usage_warnings.rs`).
        let limits = *self.usage_limits.lock().unwrap_or_else(|e| e.into_inner());
        RowInputs { summary, extras, notice, with_tools, limits }
    }

    /// `change_row`: `session_change_summary`; breakdown if owed.
    fn summary_with_tools(
        &self,
        session: &Session,
        with_tools: bool,
        change_row: Option<u64>,
    ) -> Value {
        self.live_row_value(session, with_tools, change_row)
    }

    pub fn session_detail(&self, session: &Session) -> Value {
        // Info/attach opt-in: the fold restores in background; no journal read, no wait.
        self.start_time_breakdown_seed(session);
        let m = session.meta();
        let mut v = self.session_summary(session);
        // Phone's Mode picker reads these.
        v.set("modes", super::permission_modes::of_session(&m).unwrap_or(Value::Null));
        v.set("configOptions", m.config_options.as_deref().cloned().unwrap_or(Value::Null));
        v.set("models", m.models.clone().unwrap_or(Value::Null));
        v.set("agentInfo", m.agent_info.clone().unwrap_or(Value::Null));
        v.set("agentCapabilities", m.agent_capabilities.clone().unwrap_or(Value::Null));
        v.set("usage", m.usage.clone().unwrap_or(Value::Null));
        v.set("goal", m.goal.as_ref().map(crate::goal::GoalState::to_value).unwrap_or(Value::Null));
        // Claude Code's /context, per turn.
        v.set("contextBreakdown", m.context_breakdown.clone().unwrap_or(Value::Null));
        // Plan limits: last rate_limit_event.
        v.set("usageLimits", m.usage_limits.clone().unwrap_or(Value::Null));
        // `/status` card (`session_status.rs`), this daemon's. `machine`, not `host`
        // (read as remote).
        v.set("machine", json!(crate::pairing::machine_name()));
        let argv = m.spawn_argv.as_ref().unwrap_or(&m.harness_argv);
        let profile_env = session.launch_env.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let in_profile = |k: &str| profile_env.as_ref().is_some_and(|env| env.contains_key(k));
        if let Some(facts) = crate::session_status::facts(&m.id, &m.cwd, argv, in_profile) {
            v.set("authSource", json!(facts.auth_source));
            v.set("route", json!(facts.route));
            v.set("settingsSources", json!(facts.settings));
            // API key/cloud provider: row hidden.
            if !facts.plan_limits && m.usage_limits.is_none() {
                v.set("usageLimitsApply", json!(false));
            }
        }
        // Latest commands; saves a log read.
        if let Some(commands) = &m.available_commands {
            v.set("availableCommands", Value::clone(commands));
        }
        v.set("forkSeq", json!(m.fork_seq));
        // Subagent fork (`fork_subagent.rs`): pane's "subagent of" line.
        if let Some(of) = &m.fork_of_subagent {
            v.set("forkOf", json!(of));
        }
        v.set("rulesJson", m.permission_rules.clone().unwrap_or(Value::Null));
        // HEAD at start (`git_state.rs`); `gitBranch` is now.
        v.set("gitHead", json!(m.git_head));
        // What the session's turns cost together (`turn_usage.rs`).
        v.set("totals", json!(m.totals));
        // The sub-session limits in force and where each comes from (`subsessions.rs`).
        v.set("subsessionLimits", self.subsession_limits_value(&m));
        let mut pending = session.permissions.lock().unwrap().pending_records();
        for p in &mut pending {
            p["personInstance"] = Value::String(self.person.instance().to_owned());
        }
        v.set("pending", Value::Array(pending));
        // Moved; history still arriving (`transfer_history.rs`).
        if let Some(following) = self.history_following(&session.id) {
            v.set("historyFollowing", following);
        }
        v
    }

    /// `_acpmux/status`. Every pane's connect waits on it: the app's endpoint lookup that all
    /// panes share, and the pane's first frame (its machines). So it never waits long on any
    /// one reading: the readings that may wait (host pressure, the disk, each chat's agent slot)
    /// run side by side, each under [`STATUS_READING_BUDGET`], and one that misses it is null.
    /// The config lock is never held across a wait: a writer queued behind a held read would stall
    /// every later reader. Before this, one chat whose agent was starting or ending, or a slow
    /// disk walk, held status, and every pane said "Waiting for the agent service" at once
    /// (Leo, 2026-11-12, ask-64cfa32e34).
    /// The part of [`Hub::status`] a listing reads (`_acpmux/status` with `listCounts`): the
    /// closed rows the unfiltered list holds, of those the other machines' (decision 213), and
    /// the peers. Counted, never built, and nothing awaited: under load the full status waits on
    /// its host, disk and agent reads (up to their 1 s budget each), and `ls --json` read it
    /// before its list (#58414).
    pub fn list_counts(&self) -> Value {
        let (all, live_ids) = self.session_counts();
        let closed = self.closed_listed(all.saturating_sub(live_ids));
        json!({
            "closedListed": closed.all,
            "closedRemoteListed": closed.remote,
            "peers": self.peers(),
        })
    }

    pub async fn status(&self) -> Value {
        let loading = !self.store_loaded() || !self.startup_complete();
        let low = self
            .config
            .read()
            .await
            .disk_low_bytes
            .unwrap_or(crate::recovery::DISK_LOW_DEFAULT_BYTES);
        // Live only: a close ends the agent first (`Hub::live_session_handles`); 11k
        // closed chats cost nothing.
        let sessions = self.indexed_live_sessions();
        let (all, live_ids) = self.session_counts();
        let (host_pressure, disk, agents) = tokio::join!(
            within_status_budget(async {
                if loading { Value::Null } else { self.host_pressure_status().await }
            }),
            // Disk, `disk.low`: statvfs + cached walk block; off async workers.
            within_status_budget(async move {
                if loading {
                    return Value::Null;
                }
                // Reused for a second (`qos::Recent`): no blocking hop on most calls.
                static DISK: crate::qos::Recent<u64, Value> =
                    crate::qos::Recent::new(crate::qos::STATUS_READ_KEEP);
                DISK.get(low, move || crate::recovery::disk_status(low))
                    .await
                    .unwrap_or(Value::Null)
            }),
            within_status_budget(live_agents(&sessions)),
        );
        let (host_pressure, disk) =
            (host_pressure.unwrap_or(Value::Null), disk.unwrap_or(Value::Null));
        // Null, not 0: busy to `RemoteAgentDaemon.idleForKeyedRestart`.
        let (live, other_build) =
            agents.map_or((Value::Null, Value::Null), |(l, o)| (json!(l), json!(o)));
        let stuck: Vec<Value> = sessions
            .iter()
            .filter_map(|s| {
                let m = s.meta();
                let (reason, since, error) = (m.status != SessionStatus::Closed)
                    .then(|| m.harness_failures.stuck())
                    .flatten()?;
                Some(json!({"sessionId": m.id, "name": m.name, "harness": m.harness,
                "lastSeq": m.last_seq, "state": "stuck", "stuckReason": reason,
                "stuckSince": since, "stuckError": error}))
            })
            .collect();
        // Read after every wait above and held through no other.
        let cfg = self.config.read().await;
        let exe_unstable = crate::daemon::exe_path::current_unstable();
        let closed = self.closed_listed(all.saturating_sub(live_ids));
        let (now, evictions, rehydrations) = self.eviction_counts();
        let (samples, p50, p99) = self.evicted.rehydrate_quantiles();
        let evicted = json!({"now": now, "evictions": evictions, "rehydrations": rehydrations,
            "residentCap": self.evicted.cap(), "rehydrateSamples": samples,
            "rehydrateP50Us": p50, "rehydrateP99Us": p99});
        json!({
            "version": VERSION,
            "build": build(),
            // `protocol/range.rs` and `update_inventory.rs`: NOW's version inventory
            // (`acpmux_lag`).
            "abiRange": crate::protocol::range::AbiRange::ours().json(),
            "updateInventory": crate::update_inventory::read(),
            // The turns the restarts for updates kept and cut here (`update_turns.rs`): the
            // `update_turns_lost` a Cloud updater reports, for a Mac relaunch and a package
            // upgrade too.
            "updateTurns": crate::update_turns::read_in(&crate::config::home()),
            // The protocol surfaces this build serves (`capabilities.rs`).
            "capabilities": crate::capabilities::ids(),
            // Its ABI revision and the hellos heard since the start (`abi_hello.rs`).
            "abi": crate::abi_hello::status(),
            // Eviction counts (`evict.rs`); 0 if `ACPMUX_EVICT_IDLE_SECS` is 0.
            "evicted": evicted,
            // Closed rows, unbuilt (`Hub::closed_listed`): `acpmux ls` hidden line (v2,
            // row 7b); not one snapshot.
            "closedListed": closed.all,
            // Other machines' (decision 213): not in v2, so `ls --all` reads v1 while nonzero.
            "closedRemoteListed": closed.remote,
            "pid": std::process::id(),
            // For host enroll, no process scan. Never argv: `--token` is on it.
            "exe": std::env::current_exe().ok().map(|e| e.to_string_lossy().into_owned()),
            "runsAsCmuxTuiAcp": runs_as_cmux_tui_acp(std::env::args_os()),
            // Unstable (`runner-work`, `temp`, `build-tree`): cleanup may delete it
            // (`daemon/exe_path.rs`).
            "exeStable": exe_unstable.is_none(),
            "exeUnstable": exe_unstable,
            "startedAt": self.started_at,
            // In-place restarts (`daemon/handoff.rs`); `daemon restart` waits.
            "handoffs": crate::daemon::handoffs(),
            // Chosen else hardware kind (`cmux-device-kind`): This Mac's glyph beside
            // peers' `health.device`.
            "device": cmux_device_kind::shown_kind().as_str(),
            "deviceSymbol": cmux_device_kind::shown_kind().symbol(),
            // `hub/person.rs`: app checks its keyed daemon still runs.
            "personKey": self.person.has_key(),
            "personInstance": self.person.instance(),
            "home": crate::config::home(),
            // Owner record, stops, `restart-budget-exceeded` (`daemon/supervision.rs`).
            "supervisor": crate::daemon::supervision::status(&crate::config::home()),
            "userHome": dirs::home_dir(),
            "socket": crate::config::socket_path(),
            "store": cfg.store,
            "sessions": all,
            // Undelivered (`outbox.rs`); `acpmux send --status` lists them.
            "outboxPending": self.outbox_unsettled(),
            // Its counters and gauges (`outbox_stats.rs`): `acpmux ls` ends with them.
            "outboxStats": self.outbox.stats(),
            // `hub/lock_bridge.rs`: lock, `sessions.keepAwakeWhenLocked`, sleep held.
            "lockBridge": super::lock_bridge::state(),
            // `shadow_admission.rs` verdicts; nothing defers on them.
            "shadowAdmission": crate::shadow_admission::last_verdicts(),
            "liveAgents": live,
            "hostsOnOtherBuilds": other_build,
            // Idle policy and chat costs (`residency.rs`, versioned `v`).
            "residency": self.residency_status(&sessions),
            "stuckSessions": stuck,
            "disk": disk,
            // macOS keychain access (`daemon/login_session.rs`).
            "loginSession": daemon_login_session(),
            "ownHome": crate::daemon::login_placement::own_home(
                &crate::config::home(),
                &crate::config::default_home()
            ),
            // `deny`: this daemon starts no agent process (cx-9ettq).
            "agentLaunch": crate::launch_policy::status_word(),
            // Hidden pre-created sessions; never counted above.
            "pool": self.pool_view_json(),
            // Agents survive update restarts.
            "agentHosts": self.agent_hosts_enabled(),
            "harnesses": cfg.harnesses.keys().collect::<Vec<_>>(),
            "defaultHarness": cfg.default_harness,
            "permissionPolicy": cfg.permission_policy.to_string(),
            "peers": self.peers(),
            // Scale-up state and outcome (`fleet_elastic.rs` v1).
            "scaleUp": super::admission_scale_up::ScaleUp::daemon().status(std::time::Instant::now()),
            "remoteSessions": self.remote_sessions.read().len(),
            "openWaits": self.open_waits.load(Ordering::SeqCst),
            // Near/over-cap sends (`wire_size.rs`): spots the next too-big one.
            "largeMessages": crate::wire_size::global().status(),
            // The session list each client is sent, by its name (`list_bytes.rs`).
            "listReplies": crate::list_bytes::global().status(),
            // `gauges.rs`, `server/queue_gauge.rs`: atomics and short locks only.
            "gauges": ({
                let mut gauges = crate::gauges::daemon_status();
                gauges["v2SnapshotDamagedFrames"] = json!(self.events.damaged_snapshot_frames());
                // The v2 list stream on peer links: frames dropped, held bytes (`link_v2.rs`).
                if let Some(gauges) = gauges.as_object_mut() {
                    gauges.insert("v2PeerLink".into(), self.link_v2.counters.status());
                }
                gauges
            }),
            "webUrl": web_url(&cfg),
            "listen": cfg.web_listener().map(|w| w.listen.clone()),
            "ready": self.startup_complete(),
            "loading": self.loading_status(),
            "loginEnv": crate::login_env::state(self.login_env_requested.load(Ordering::SeqCst)),
            // Chief home from env (`config/chief_builtins.rs`); none: app hands off.
            "chiefMuxHome": crate::config::chief_builtins::Context::current().chief_home,
            // CPU/RAM budget, share (`host_load.rs`)
            "host_pressure": host_pressure,
            // Scope budgets, use (`hub/session_budget_watch.rs`), versioned.
            "sessionBudgets": super::session_budget_watch::status(),
            // Typing-wake outcomes (`compose_wake.rs`, RFD 0072 parallel start).
            "composeWakes": crate::compose_wake::status(),
            // Who/until/count (`session_hold.rs`): unseen hold idled chats 2026-11-25.
            "fleetHold": self.fleet_hold_shown(),
        })
    }
}

/// Per-reading wait cap, under the 5 s `AgentPaneHost.lookupStatusAttempts` ask.
// Past it: null, not error; status answers.
pub(crate) const STATUS_READING_BUDGET: std::time::Duration = std::time::Duration::from_secs(1);

/// `reading`, or None when it misses [`STATUS_READING_BUDGET`].
async fn within_status_budget<T>(reading: impl std::future::Future<Output = T>) -> Option<T> {
    tokio::time::timeout(STATUS_READING_BUDGET, reading).await.ok()
}

/// Live agents, and those on another build's host. Never waits on a child lock: a
/// start/detach holds it, and a slow one stalled every pane (cmuxterm-hq#8489). Held means
/// live (as `idle.rs` counts); its build is read next status.
async fn live_agents(sessions: &[Arc<Session>]) -> (usize, usize) {
    let (mut live, mut other_build) = (0, 0);
    for s in sessions {
        let Ok(slot) = s.child.try_lock() else {
            live += 1;
            continue;
        };
        if let Some(child) = slot.as_ref() {
            live += 1;
            if host_build_differs(child.host_build().as_deref(), build()) {
                other_build += 1;
            }
        }
    }
    (live, other_build)
}

/// `cmux-tui acp …`, incl. enroll's `~/.local/bin/acpmux` link.
pub(crate) fn runs_as_cmux_tui_acp<A: AsRef<std::ffi::OsStr>>(
    args: impl IntoIterator<Item = A>,
) -> bool {
    let mut args = args.into_iter();
    let first = args.next();
    first.is_some_and(|a| std::path::Path::new(a.as_ref()).file_name() == Some("cmux-tui".as_ref()))
        && args.next().is_some_and(|a| a.as_ref() == "acp")
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "views_lane_tests.rs"]
mod lane_tests;

/// `render_row`'s inputs: a cached row is reused only if all match (`live_rows.rs`).
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct RowInputs {
    summary: crate::protocol::session::SessionSummary,
    extras: Vec<(&'static str, Value)>,
    notice: bool,
    with_tools: bool,
    limits: crate::config::UsageLimits,
}

/// The row from its inputs: pure, so equal inputs give equal bytes.
pub(crate) fn render_row(inputs: &RowInputs) -> Value {
    let mut summary = serde_json::to_value(&inputs.summary).unwrap_or(Value::Null);
    for (key, value) in &inputs.extras {
        summary.set(*key, value.clone());
    }
    if inputs.notice
        && let Some(turn) = summary.get_mut("turn").and_then(Value::as_object_mut)
    {
        // A History of the person's prompts leaves it out (`turn.notice`).
        turn.insert("notice".into(), Value::Bool(true));
    }
    let warnings = super::usage_warnings::usage_warnings(&summary, &inputs.limits);
    summary.set("usageWarnings", json!(warnings));
    decide(&mut summary);
    set_composer_status(&mut summary, inputs.with_tools);
    summary
}

#[cfg(all(test, acpmux_tests_hub))]
mod forks_any_turn_tests {
    use serde_json::json;

    fn meta(harness: &str) -> crate::store::SessionMeta {
        serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": "s", "name": "s", "harness": harness,
            "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 2
        }))
        .unwrap()
    }

    /// Leo, 2026-11-11: "why are only some chats forkable". Claude Code forks any turn,
    /// by kind (`fork.rs`).
    #[test]
    fn a_claude_code_profile_under_any_family_forks_every_turn() {
        let mut config: crate::config::Config = serde_json::from_value(json!({"harnesses": {
            "claude-sr2": {"argv": ["claude-sr2"], "kind": "claude-stdio", "family": "claude-sr2"},
            "codex": {"argv": ["codex-acp"]},
            "opencode": {"argv": ["opencode", "acp"], "family": "opencode"},
        }}))
        .unwrap();
        config.store.mode = crate::config::StoreMode::Memory;
        let hub = crate::hub::Hub::new(config, Box::new(crate::store::MemoryStore::default()));
        assert_eq!(hub.forks_any_turn(&meta("claude-sr2")), Some(true));
        assert_eq!(hub.forks_any_turn(&meta("codex")), Some(true));
        assert_eq!(hub.forks_any_turn(&meta("opencode")), Some(false));
        assert_eq!(hub.forks_any_turn(&meta("gone")), Some(false));
    }

    /// Built during a config write: unknown, never false, which would hide Fork and Edit
    /// on earlier messages.
    #[test]
    fn a_summary_built_during_a_config_write_leaves_forks_any_turn_unknown() {
        let mut config: crate::config::Config =
            serde_json::from_value(json!({"harnesses": {"codex": {"argv": ["codex-acp"]}}}))
                .unwrap();
        config.store.mode = crate::config::StoreMode::Memory;
        let hub = crate::hub::Hub::new(config, Box::new(crate::store::MemoryStore::default()));
        let writing = hub.config.try_write().unwrap();
        let unknown = hub.forks_any_turn(&meta("codex"));
        drop(writing);
        assert_eq!(unknown, None, "a contended read is unknown, not false");
        assert_eq!(hub.forks_any_turn(&meta("codex")), Some(true), "known again once written");
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "views_status_tests.rs"]
mod status_tests;

/// Login session (keychain readable)? true/false, `"unknown"` unreadable; null off macOS.
fn daemon_login_session() -> Value {
    #[cfg(target_os = "macos")]
    return match crate::daemon::login_session::in_login_session() {
        Some(here) => Value::Bool(here),
        None => Value::String("unknown".into()),
    };
    #[cfg(not(target_os = "macos"))]
    Value::Null
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "views_time_breakdown_tests.rs"]
mod time_breakdown_tests;

#[cfg(all(test, acpmux_tests_hub))]
#[path = "views_status_budget_tests.rs"]
mod status_budget_tests;

// Times thread CPU with clock_gettime, which windows-gnu libc lacks.
#[cfg(all(test, acpmux_tests_hub, unix))]
#[path = "composer_status_cost_tests.rs"]
mod composer_status_cost_tests;
