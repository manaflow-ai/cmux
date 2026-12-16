//! Part of `Hub`; see `hub/mod.rs`.

use super::*;
use cmux_json::JsonSet as _;

mod host_build;
mod host_load;
mod reserve_shadow;
mod status_share;
mod update_turns;

pub(crate) use host_build::{
    host_build_differs, live_host_build, other_build_host_line, other_build_hosts_line,
};

/// The mux record of a change in how many subagents a session runs (`hub/tap.rs`), which
/// watchers hear as `_acpmux/session_changed` with the new `subagentsRunning`.
pub const SUBAGENTS_RUNNING: &str = "subagents_running";

/// The most running subagents a summary names (`subagentNames`); `subagentsRunning` counts all.
pub const SUBAGENT_NAMES: usize = 5;

/// What a session runs below its turn now, as its summary says it.
#[derive(Debug, PartialEq)]
pub(crate) struct RunningWork {
    /// Its subagents that run now, at any depth (`SubagentTree::running_now`).
    pub subagents: usize,
    /// The first [`SUBAGENT_NAMES`] of their labels, oldest first; an unnamed one has none.
    pub names: Vec<String>,
    /// Its background commands that run now (`processes.rs`).
    pub commands: usize,
}

/// `session`'s running work: without a running turn (`turn_runs` false) only its background
/// subagents still run. `commands` is the session's running background commands.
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

/// The detail-only member a census row leaves out beside the inventory: a chat's time
/// breakdown, its spans one per turn (`hub/time_breakdown.rs`).
pub(crate) const CENSUS_LEAVES_OUT: &str = "timeBreakdown";

/// The most of a chat's title a census row shows. A harness may title a chat with its whole first
/// prompt: one fleet host's list rows came to 4 KB each with them, and its list of 3,700 to more
/// than one message holds (2026-10-30). The list and the `session_changed` rows a watch without
/// tools hears cut the same (both are `session_list_summary`), so they never show one chat under
/// two titles; `session info` and attach keep the whole title.
const TITLE_CHARS: usize = 200;

/// `title`, or for a longer one its first [`TITLE_CHARS`], folded, and masked before it is cut
/// as a lane's title is ([`masked_cut`]): a secret the cut would split is masked whole, never
/// left as a head a peer's masking no longer knows (`peer_text.rs`).
pub(super) fn summary_title(title: &str) -> String {
    if title.chars().nth(TITLE_CHARS).is_none() {
        title.to_owned()
    } else {
        masked_cut(title, TITLE_CHARS)
    }
}

pub use crate::meta_fields::SPAWNED_BY_TAG;
const COORDINATOR_PARENT_TAG: &str = "mux.parent";

/// The direct parent has the same precedence as lineage_of(), without walking
/// ancestors to calculate a root that chat decoration never uses.
fn activity_parent(m: &SessionMeta) -> Option<&str> {
    m.lineage
        .as_ref()
        .map(|l| l.parent.as_str())
        .or_else(|| m.subsession.as_ref().map(|s| s.started_by.as_str()))
        .or_else(|| live_activity_tag(m, SPAWNED_BY_TAG, crate::store::now_ms()))
}

/// [`activity_parent`], for the closed-row cache (`Hub::cached_closed_summary`).
pub(crate) fn activity_parent_id(m: &SessionMeta) -> Option<&str> {
    activity_parent(m)
}

/// When the first of `m`'s tags that has not expired by `now` expires.
pub(super) fn next_tag_expiry(m: &SessionMeta, now: u64) -> Option<u64> {
    m.tags.values().filter_map(|tag| tag.expires_at).filter(|at| *at > now).min()
}

/// What another session's summary reads of `m`, hashed: whether it is a listed parent
/// ([`Hub::spawned_by`]: its lineage, sub-session link and `spawnedBy` and `archived` tags, with
/// their expiry) and the lineage root walk's step through it ([`Hub::lineage_of`]). A metadata
/// commit that changes it marks every cached closed row stale (`meta_save.rs`); any other commit
/// marks only its own.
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

/// Whether a session is agent-started or ephemeral background work and therefore must be
/// explicitly opened before a client projects it into an automatic sidebar row. An ephemeral
/// one-shot (`acpmux exec`, `run --ephemeral`, fs-slot-gate's probes) lives for seconds: drawn,
/// it is a row that appears and is gone (Leo, 2026-11-30: "the sidebar keeps redrawing adjusting
/// things keep moving and getting added"). The durable `parent` and validated `spawnedBy`
/// fields cover current and older daemons; the raw tags preserve the classification when a
/// parent is gone or a coordinator child predates lineage recording.
fn sidebar_requires_open(summary: &Value) -> bool {
    let nonempty = |value: Option<&Value>| {
        value.and_then(Value::as_str).is_some_and(|value| !value.is_empty())
    };
    let tags = summary.get("tags");
    summary.get("ephemeral").and_then(Value::as_bool) == Some(true)
        || nonempty(summary.get("parent"))
        || nonempty(summary.get("spawnedBy"))
        || nonempty(tags.and_then(|tags| tags.get(SPAWNED_BY_TAG)))
        || nonempty(tags.and_then(|tags| tags.get(COORDINATOR_PARENT_TAG)))
        || nonempty(tags.and_then(|tags| tags.get(super::lane_reports::TAG)))
}

/// The session's status dot, decided here once so every client draws the
/// same one (cx-zlox). First match wins:
///
/// - `input`: a permission or question waits for the person, here or in an
///   open sub-session below it (`subsessionsWaiting`, `asks_below.rs`).
/// - `working`: a turn runs.
/// - `failed`: the last turn failed (also when the agent then exited), and no work the session
///   started since it ended runs (`subagentsWorkingSince` later than `lastTurn.endedAt`).
/// - `lost`: the agent process is gone (`disconnected`, or a peer's
///   `unreachable`) and the chat's last turn did not answer. A chat with
///   no turn yet has nothing to lose.
/// - `working` again: work the session started runs on past its last turn
///   (`subagentsWorkingSince`: a background subagent or a working
///   sub-session, `work_below.rs`), except on a peer gone unreachable. A
///   task is not done until its subagents are (manaflow-ai/cmux#25230). So
///   is a background command its turn left running (`commandsRunning`, a
///   Claude background shell): the chat shows it running, and its row spun
///   for none (manaflow-ai/cmux#32727). Only the dot: the turn's unread mark
///   and its end notice do not wait for the command.
/// - `done`: the last turn answered. Whether the person saw it is each
///   client's own record.
/// - null: nothing to show (no turn yet, a cancelled turn, closed).
///
/// A peer's session that is `unreachable` mid-turn or with a question
/// waiting is `lost`: that turn cannot answer, nor the question be answered.
/// So is a `disconnected` one whose turn has not ended yet (the agent died
/// before its turn recorded `lastTurn`).
///
/// Reads only the summary's own fields, so a summary whose `status` changes
/// afterwards (a peer going unreachable) is re-decided from it.
/// Work below the turn (`subagentsWorkingSince`) began after the last turn ended, or the last
/// turn has no end time: that work is newer than the turn.
fn works_since_last_turn(summary: &Value) -> bool {
    let Some(since) = summary["subagentsWorkingSince"].as_u64() else { return false };
    summary["lastTurn"]["endedAt"].as_u64().is_none_or(|ended| since >= ended)
}

pub fn status_indicator(summary: &Value) -> Option<&'static str> {
    let status = summary["status"].as_str().unwrap_or_default();
    let last = super::stalled_turn::shown_last_status(summary);
    let answered = last == Some("completed");
    // A clean turn after it (a background or trigger turn, `background_turn.rs`) shows the chat
    // works again: its failure no longer reads `failed` or `lost`.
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
        // acpmux holds a turn a capacity error cut and goes on by itself (`row_last_turn`).
        _ if last == Some("capacity") => Some("working"),
        // Work the session started after its failed turn ended, or a clean turn after it (a
        // background or trigger turn, `background_turn.rs` `recoveredAt`), is newer than the
        // failure: the chat is working again, not erroring (Leo, 2026-11-27: "this isn't leaving
        // the tab icon even after you're not erroring anymore").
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

/// The keys of a turn's result kept as the session's `lastTurn` (its `detail` names why a turn
/// ended without an answer, e.g. `outcome_unknown`).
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
    /// Ends a turn no one heard the outcome of (`outcome_unknown`: a daemon restart, or a host
    /// that never got the prompt). The session shows that turn failed (`lastTurn`, its lane),
    /// recorded before the record goes out, as every turn's end is.
    pub(super) fn append_unknown_outcome(&self, session: &Session, result: Value) {
        self.append_stamped_turn_result(session, result);
    }

    /// The agent's own answer to a turn settled `outcome_unknown` ("never received this turn's
    /// prompt") came after all: the turn ended as it says. Its reply is in the log already; this
    /// records the end (`turn_end`, a completed `turn_result`, `lastTurn`) over the provisional
    /// failure. Not when a later turn has begun or ended since.
    pub(super) fn settle_late_answer(&self, session: &Session, failed: &Value, answer: &Value) {
        let later = session.turn.lock().unwrap().is_some()
            || session.read_meta(|m| {
                m.last_turn.as_ref().and_then(|t| t.get("status")).and_then(Value::as_str)
                    != Some("failed")
            });
        if later {
            return;
        }
        let stop = answer.get("stopReason").cloned().unwrap_or(Value::Null);
        let (seq, id) = (failed.get("turnSeq"), failed.get("turnId"));
        self.append(
            session,
            "mux",
            "turn_end",
            json!({"stopReason": stop, "turnId": id, "turnSeq": seq}),
        );
        let status = if stop.as_str() == Some("cancelled") { "cancelled" } else { "completed" };
        self.append_stamped_turn_result(session, json!({"status": status, "stopReason": stop, "detail": "late_answer", "turnSeq": seq, "turnId": id, "promptId": failed.get("promptId"), "trigger": failed.get("trigger")}));
        self.save_meta(session);
    }
}

/// The session's lane (cx-v9k2f): what a coordinator watching many agents
/// needs at a glance, decided here once from the summary's own fields.
///
/// - `working` since its turn started, or since its subagents work on past
///   its last turn.
/// - `input`: a permission or question waits for the person.
/// - `failed` since its last turn ended, with that turn's error text (an
///   agent dead on "Credit balance too low" must not read as idle).
/// - `lost`: the agent process is gone without an answer.
/// - `idle` since its last turn ended, or since it was created.
///
/// A session lost mid-turn (its agent or its peer gone before the turn
/// ended) is lost since it went, and its `lastTurn` is the turn before: no
/// error from it. Waiting reads `inputSince` (when it began waiting), so a
/// later record or a draft save does not move it.
///
/// `step` is what it is doing now (hq#2509), see `lane_step`; `title` is the
/// session's title, else its latest prompt. The lane's error, step and title
/// are masked (`secret_scan`), so a view that reads only the lane never shows
/// a pasted secret. So is the running turn's `activity`
/// (`hub/activity.rs`): a tool call's title is often a command with its
/// arguments. The summary's other fields (`turn.prompt`, `lastPrompt`,
/// `lastMessage`, `preview`, `title`) carry the raw text, masked only on the
/// way to a peer daemon (`server/peer_text.rs`).
///
/// `stalledSince`: a working lane whose turn has stalled (`hub/activity.rs`), since when.
///
/// `{state, since, error, step, title, stalledSince, requiresOpen}`; null for a closed session.
pub fn lane(summary: &Value) -> Value {
    if summary["status"] == "closed" {
        return Value::Null;
    }
    let updated = summary["updatedAt"].as_u64();
    let in_turn = !summary["turn"].is_null();
    // A session with turns but no `lastTurn` (saved before it existed) is not idle since it was made.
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

/// The lane's step, one line: the running turn's prompt, else the agent's
/// last reply line. Masked before it is folded and cut, so a cut never
/// leaves part of a secret unmasked. Null when there is neither, or when a
/// person's own message is the last one (it says nothing new).
fn lane_step(summary: &Value) -> Value {
    // A chat waiting for capacity says so, never its harness's raw "API Error: 529 …" reply
    // (`capacity_wait.rs`): "paused for capacity, resumes ~22:41Z".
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

/// The lane's title: the session's title, else its latest prompt, masked and
/// cut like the step. Null when there is neither.
fn lane_title(summary: &Value) -> Value {
    let title = summary["title"].as_str().filter(|t| !t.trim().is_empty());
    let line = title.or_else(|| summary["lastPrompt"].as_str()).map(masked_line);
    line.filter(|l| !l.is_empty()).map_or(Value::Null, Value::String)
}

/// `text` folded to one line, masked and cut to `LANE_STEP_CHARS`.
fn masked_line(text: &str) -> String {
    masked_cut(text, LANE_STEP_CHARS)
}

/// `text` folded to one line, masked and cut to `max` characters. Only the
/// head of the folded text is scanned (a pasted log can be megabytes), and it
/// is masked before the cut, so a cut never leaves part of a secret unmasked.
/// The head is cut after folding: a raw cut inside a token behind a blank run
/// would leave the token's head unmasked once the run folds away.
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

/// A turn's error masked, lines kept. An error can be a whole pasted log, so
/// only its head is scanned, and it is cut well inside that head after
/// masking, so a secret that straddles the cut is still masked whole.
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
/// How much of a step or title is scanned: far past the cut, so a secret
/// that starts before it is still whole.
const LANE_SCAN_CHARS: usize = 4096;

/// Set the summary's derived fields: its status dot and its lane.
/// A summary that is not an object (a peer's bad row) is left as it is.
pub fn decide(summary: &mut Value) {
    let indicator = status_indicator(summary).map_or(Value::Null, Value::from);
    summary.set("indicator", indicator);
    let lane = lane(summary);
    summary.set("lane", lane);
    super::session_state::set(summary, crate::store::now_ms());
}

/// Set the summary's `composerStatus` from its own fields (`protocol/composer_status.rs`): a
/// fixed set of key reads and at most a handful of items and nine facts, whatever the row holds.
/// `whole` for a read with tools; else the census form (`composer_status::census`), and no
/// member at all when it has nothing worth a census row.
pub(crate) fn set_composer_status(summary: &mut Value, whole: bool) {
    use crate::protocol::composer_status::{SessionFacts, census, composer_status};
    if !summary.is_object() {
        return;
    }
    let status = composer_status(&SessionFacts::from_summary(summary));
    let status = if whole { Some(status) } else { census(status) };
    put_composer_status(summary, status);
}

/// A census row's `composerStatus` (`composer_status::census`) from the whole one it carries.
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

/// The summary's `lastMessage`, one sidebar line: the last line of words in
/// the agent's reply, or the prompt while the turn has not answered yet.
/// Null before the first prompt.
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

/// What limits a session's agent as far as acpmux can tell. `policy` is
/// always the acpmux permission policy (the session's own, else
/// `default_policy`), so sessions on different harnesses compare; the
/// harness's mode is only named in `detail`. Host isolation is never
/// claimed, and no sandbox is inferred from a mode name.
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

    /// `enforcement` with the daemon's default policy (unknown only while
    /// the configuration is being written).
    pub(crate) fn session_enforcement(&self, m: &SessionMeta) -> Value {
        let mut report = enforcement(m, self.config.try_read().ok().map(|c| c.permission_policy));
        // Build, Plan and custom OpenCode agents are independent of the chat's approvals.
        // Older daemons do not speak these two synthetic permission modes.
        if m.family.as_deref().unwrap_or(&m.harness) == "opencode"
            && !m.remote_origin
            && !m.restricted
            && matches!(report.get("policy").and_then(Value::as_str), Some("ask" | "approve-all"))
        {
            report.set("openCodeAccess", Value::Bool(true));
        }
        report
    }

    /// The session whose agent started this one, as the chat lists fold it (`spawnedBy`): its
    /// lineage parent (`lineage.rs`), else the `spawnedBy` tag an older acpmux client set after a
    /// `session/new` sent from inside a session it could not prove (the caller's
    /// `ACPMUX_SESSION_ID`). A child lists under it, never on its own in a chat list. Kept only
    /// while that session is here, listed (not archived) and a root itself: one level, so a loop
    /// of tags or a parent nobody sees never hides a chat. `parent` gives the whole tree.
    pub fn spawned_by(&self, m: &SessionMeta) -> Option<String> {
        self.listed_parent(&m.id, activity_parent(m)?.to_owned())
    }

    /// Chat decoration needs only the direct parent, never the full metadata or
    /// the lineage root walk. Release the child's lock before looking up its parent.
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

    /// The whole row of a chat for the `session_changed` that follows one of its records: its
    /// summary, with the time breakdown only when the row owes it
    /// (`time_breakdown::State::row_snapshot`). Built once per record (`HubEvent::row`).
    pub(crate) fn session_change_summary(&self, session: &Session, seq: u64) -> Value {
        self.summary_with_tools(session, true, Some(seq))
    }

    /// Start restoring a chat's time breakdown off the request path, at most one at a time. Until
    /// it is done, Session Info and attach carry no breakdown; the next read after it does. It
    /// restores the saved copy (`time_breakdown::FILE`) and folds only the records past it; a
    /// chat with none is not folded from its log here (see [`Self::start_time_breakdown_backfill`]).
    fn start_time_breakdown_seed(&self, session: &Session) {
        self.spawn_time_breakdown_seed(session, false);
    }

    /// The one fold of a chat's whole journal, for a chat with no saved copy (one an older daemon
    /// wrote, or a new one): started by a turn's end, never by an open, so no open of a chat
    /// reads its whole log. It saves the copy, so no later daemon folds that chat again.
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
            // One seed at a time; a backfill asked of a running one is kept for it to run, not
            // dropped (`seed_time_breakdown` reads it under this lock before it lets go).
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

    /// [`Self::seed_time_breakdown`] for a server test that needs a chat with a breakdown.
    #[cfg(test)]
    pub(crate) fn seed_time_breakdown_for_test(&self, session: &Session) {
        self.seed_time_breakdown(session, false);
    }

    /// Whether a time-breakdown seed of the chat is running, for a server test that waits out
    /// the one an attach started.
    #[cfg(test)]
    pub(crate) fn time_breakdown_seeding_for_test(&self, session: &Session) -> bool {
        session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner()).seeding
    }

    /// Restore a chat's breakdown from its saved copy and fold the records past it, then keep the
    /// reducer current at the append seam. A chat with no usable copy is folded from its whole
    /// log only when `backfill` says so (or its store holds no files to read): an open never
    /// does. Most of the read runs without the append lock; only the tail written meanwhile is
    /// read under it, so the seed and the next appended record are one ordered view and no record
    /// counts twice.
    ///
    /// The seed lets go (`seeding`) only under the breakdown's lock, after it reads whether a
    /// turn's end asked for the fold while it ran (`backfill_asked`): an open's seed that installs
    /// nothing runs that fold before it ends, so the ask is never lost to the order the two came
    /// in (review of #42481, F2).
    pub(super) fn seed_time_breakdown(&self, session: &Session, backfill: bool) {
        let mut backfill = backfill;
        loop {
            self.seed_time_breakdown_once(session, backfill);
            let mut state = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
            // Asked while this pass ran (a backfill that failed included): one more pass, as the
            // backfill. Bounded by the turns that end meanwhile, each of which asks once.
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
        // Only which way to read past the copy: the meta can lag the log (the append seam saves
        // the copy before it counts the record there, and a hard stop or an open before the
        // log's catch-up leaves it behind), so it never decides whether the copy is used.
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
                // A copy past the log's own end (another log's, or one whose journal lost its
                // tail): not used, whatever the meta says (review of #42481, F1).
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
            // Saved at once when it was folded from the log, and once enough records passed
            // the copy it restored; the append seam saves it after that.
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
        // The chat pane and its census row carry the breakdown without waiting for a record.
        if installed {
            self.row_notice(session, "time_breakdown");
        }
    }

    /// Folds the records past `seed` into it, and says whether the log holds the record `seed`
    /// ends at (always, for a fold from nothing): the check that a saved copy is this log's,
    /// made against the log itself. With `back`, they are read from the log's end backwards and
    /// folded in order, which costs only the records past the copy; a forward read past them
    /// reads the whole segment that holds them.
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

    /// Saves the fold's bytes beside the chat's log. A cache: the next daemon folds the records
    /// past an older copy when this one fails.
    ///
    /// The path is the chat's id's folder, and the seed and the append seam write after they let
    /// go of the append lock, so a purge and a new chat under the same id can land in between: the
    /// purged chat's fold must not go into the new chat's folder (review of #42481, F3). So the
    /// write runs under the breakdown's lock, which a purge takes to mark the chat purged
    /// (`turns.rs` `kill_held`): a write that sees the chat not purged lands before its folder is
    /// deleted, and none starts after. Callers must not hold that lock.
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

    /// Return the breakdown only after a detail/attach read has seeded it. Summary and census
    /// paths must never scan a journal or take the append lock just to decorate a row.
    fn cached_time_breakdown(
        &self,
        session: &Session,
    ) -> Option<crate::hub::time_breakdown::TimeBreakdown> {
        let state = session.time_breakdown.lock().unwrap_or_else(|e| e.into_inner());
        state.initialized.then(|| state.snapshot(crate::store::now_ms()))
    }

    /// Census rows omit the inventory and cut a long title (`TITLE_CHARS`); `_acpmux/info` and
    /// attach keep both.
    pub(crate) fn session_list_summary(&self, session: &Session) -> Value {
        self.summary_with_tools(session, false, None)
    }

    /// Whether `fork_through.rs` and `fork.rs` fork this chat through any completed turn: its
    /// profile cuts a conversation at a turn (`config::turn_cut`), by kind, not by family name (a
    /// Claude Code profile under a family name of its own is Claude Code too). None (unknown)
    /// while the configuration is being written: a config write emits session events under its
    /// lock, and a summary built then must not say false, which would take Fork and Edit off a
    /// Claude or Codex chat.
    pub(crate) fn forks_any_turn(&self, m: &crate::store::SessionMeta) -> Option<bool> {
        let cfg = self.config.try_read().ok()?;
        Some(cfg.profile(&m.harness).and_then(|p| crate::config::turn_cut(&m.harness, p)).is_some())
    }

    /// Everything a row reads from the session and the daemon, owned and comparable: two
    /// equal gathers render the same row (`render_row`, `live_rows.rs`).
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
        // Shared, not cloned: the clone was over a third of a row build (`meta_cell.rs`).
        let m = session.meta_shared();
        let waiting = self.waiting_on(session);
        let turn = session.turn();
        // The running turn's prompt is acpmux's notice, not anyone's words (`prompt_line::is_notice`).
        let notice = turn.as_ref().is_some_and(|t| t.notice);
        let lineage = self.lineage_of(&m);
        let stall_after = self.config.try_read().ok().and_then(|c| c.stalled_turn());
        let heard_at = session.last_model_at.load(Ordering::Relaxed);
        // After `turn`: a retry's turn that started since is seen there (`retry_row`).
        let (retry, retry_deciding) = self.retry_row(session, m.last_turn.as_ref());
        // The running turn's model answered (`TurnActivity::answered`; its harness's own API
        // error is no answer): whatever cut the turn before it (capacity, a rate limit) is gone.
        let answered = turn.as_ref().is_some_and(|t| t.doing.answered);
        let loop_episode = if m.status == SessionStatus::Closed
            || turn.as_ref().is_none_or(|current| {
                session.stalled_counted.lock().unwrap_or_else(|e| e.into_inner()).as_deref()
                    != Some(current.turn_id.as_str())
            }) {
            None
        } else {
            session.loop_detector.lock().unwrap_or_else(|e| e.into_inner()).active().cloned()
        };
        // Harness failure state has scheduling meaning beyond the UI. A tool loop remains a
        // running turn and is reported separately as `loopEpisode`.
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
            icon: m.icon.clone().or_else(|| cloud_v2_agent_icon(&m)),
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
            ephemeral: crate::session_env::ephemeral(&m.session_env),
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
            // The person's unsent text (`set_composer_draft`): an idle app update waits for it.
            has_draft: has_draft(&m),
            pinned: m.pinned,
            // Background work no turn shows: an idle app update waits for it too.
            working_below: self.holds_work_below_read(session),
            residency: serde_json::to_value(self.residency_of(session, m.status)).ok(),
            // A turn failed: the prompts that waited behind it wait for a client to resume them.
            queue_paused: session.queue_paused(),
            // A daemon start holds its queue until a person opens it (`protected_hold.rs`).
            person_hold: self.person_hold(session),
            // The account's rate limit holds every turn until the reset (`rate_hold.rs`).
            rate_limited_until: session.rate_hold.until(),
            // Parked after six failed turns in a row: goes on at `acpmux retry` (`rate_hold.rs`).
            rate_limit_parked: session.rate_hold.parked(),
            // Its queued prompt waits for a run slot of its parent (`subsession_runs.rs`).
            waits_for_slot: self.waits_for_slot(&m),
            // An agent start under way (`lifecycle.rs` holds `spawn_lock` until the agent answered
            // session/new or session/load): the busy("starting") of `stop_if_idle.rs`. So is a
            // prompt's start that waits to be tried again (`start_retry.rs`).
            starting: session.spawn_lock.try_lock().is_err()
                || session.start_retry_waits.load(Ordering::SeqCst),
            // A launch credential only this daemon's memory holds (`credentials.rs`).
            credential_only_here: self.credential_only_here(session, &m),
            // Being moved to another daemon (`transfer_out.rs`): it takes no prompt meanwhile.
            moving: session.moving().is_some() && m.moved_to.is_none(),
            // Moved away for good (`transfer_out.rs` commit): where it runs now.
            moved_to: m.moved_to.clone(),
            // Shows a conversation another app runs (`watch.rs`): it takes no prompt until taken over.
            watching: m.watching.as_ref().map(|w| w.family.clone()),
            // The agent takes a prompt mid-turn (`_meta.acpmux.steer`); else a steer waits, or
            // with `interrupt` stops the turn and runs next.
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
                    // Another agent's message the person's Stop holds (`cancel.rs`): it waits for
                    // their next completed turn or a resume, not for the turn to end.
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
            effort: current_effort(&m),
            pending_effort: super::start_defaults::pending_effort(session, &m),
            policy: m.permission_policy.clone(),
            enforcement: self.session_enforcement(&m),
            rules: m.permission_rules.is_some(),
            // The chat's tools and whether `_acpmux/set_tools` can change them (`hub/tools.rs`).
            tools: with_tools.then(|| m.tools.rows.iter().map(Into::into).collect()),
            tools_mutable: with_tools.then_some(m.tools.mutable),
            // The MCP servers the harness reported loaded (cx-ncc.105), never guessed from config.
            mcp_servers: crate::protocol::session::McpServerSummary::loaded(&m.tools.rows),
            tags: live_tags(&m),
            state_seq: session.state_seq.load(Ordering::SeqCst),
            unread: m.unread,
            unread_turns: m.unread_turns,
            seen_seq: m.seen_seq,
            last_return: m.last_return,
            // A turn acpmux waits out a capacity error for reads `capacity` (`auto_resume.rs`).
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
                answered,
            ),
            // A retry of its failed last turn waits, or is being decided (`auto_resume.rs`).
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
            // What its harness spent and holds, as the last read found it (`usage_view.rs`).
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
        // Every value the row's own keys take, in the order they are set: `render_row` writes
        // them, so a list that gathers the same inputs reuses the bytes (`live_rows.rs`).
        let mut extras: Vec<(&'static str, Value)> = Vec::with_capacity(24);
        extras.push(("qualifiedSessionId", Value::String(receipt.qualified_id())));
        extras.push(("sessionReceipt", receipt.to_value()));
        // Peers need the placement to list terminal chats. Do not export any
        // other session environment, or mistake a terminal ID for a tab ID.
        if let Some(workspace) = m.session_env.get("CMUX_WORKSPACE_ID") {
            extras.push(("workspaceId", json!(workspace)));
        }
        if let Some(tab) = m.session_env.get("CMUX_TAB_ID")
            && let Some(link) = crate::workspace_roster::tab_link(tab)
        {
            extras.push(("tab_link", Value::String(link)));
        }
        // Where its journal's own recovery at the end begins, while it ends the journal: the
        // owner restores a copy past it from there, however far `lastSeq` is (review of #37284
        // at 8b5f3063, F2: a recovery as long as the copy was past it hid the copy).
        if let Some(from) = m.recovered_after.filter(|from| *from < m.last_seq) {
            extras.push(("recoveredAfter", json!(from)));
        }
        // The branch its folder has checked out now (`git_watch.rs`); null on
        // a detached HEAD or outside a repository.
        extras.push(("gitBranch", json!(self.git_branch_now(&m))));
        // The account's plan usage limits as its harness last reported them (Claude Code's
        // rate_limit_event, Codex's rateLimits; `{windows: [{id, usedPercent, resetsAt?}], plan?,
        // credits?}`), null before one: the daemon's chat list and the extensions' usage meter
        // read them from the list, without a detail read per chat. No credential or email.
        extras.push(("usageLimits", m.usage_limits.clone().unwrap_or(Value::Null)));
        // A cold-archived chat's preview (`cold_archive.rs`): the list draws it without its log.
        if let Some(cold) = &m.cold {
            extras.push(("coldArchive", json!(cold)));
        }
        // Who closed it, why, and how its work ended (`close_why.rs`): a fleet tool lists the
        // unfinished closes from `ls --closed --json`.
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
        // How many of the daemon's background tasks it runs (`bg_tasks.rs`,
        // `session-bg-facts-v1`): they stay here when it moves, so rebalance holds it.
        extras.push(("bgTasksRunning", json!(self.bg_running_count(session))));
        // Those of them that are re-armable waits (`rearm.rs`, `session-bg-waits-v1`): a move
        // starts each again at the destination, so rebalance moves a session whose every task
        // is one.
        extras.push(("bgWaits", json!(self.bg_waits(session))));
        // Other sessions' messages its Claude Code holds (`native_messaging.rs`): `acpmux pending`.
        extras.push(("heldMessages", super::native_messaging::held_messages(session)));
        // Its inbox's held-message deadlines (`inbox.rs`, "Deadlines"): NOW counts a session with
        // a message past its deadline red, from this field in one `ls` call.
        let (overdue, due_at) = super::inbox::deadline_row(session, &m);
        extras.push(("inboxOverdue", json!(overdue)));
        extras.push(("inboxDueAt", json!(due_at)));
        // How many open sub-sessions below it wait on the person, and since when (`asks_below.rs`).
        let waiting = self.subsessions_waiting(session);
        extras.push(("subsessionsWaiting", json!(waiting.map_or(0, |(count, _)| count))));
        extras.push(("subsessionsWaitingSince", json!(waiting.map(|(_, since)| since))));
        // What runs below it now (the sidebar hover card, Leo 2026-11-01: "this hover preview
        // being able to see the # of associated subagents and whatnot"): its running subagents,
        // their first names, and its running background commands (`running_work`).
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
        // The build its live agent host runs, and whether it differs from this daemon's: a
        // host that has not hibernated since an update (`views/host_build.rs`).
        let host_build = host_build::live_host_build(session);
        extras
            .push(("hostBuildDiffers", json!(host_build_differs(host_build.as_deref(), build()))));
        extras.push(("hostBuild", json!(host_build)));
        // A profile change keeps its specific reason; route, credential, gateway, capacity and
        // stale-host changes expose the generic quiet wait so a long-lived background task is
        // visible while it safely finishes (`idle.rs`).
        let profile_pending = session
            .profile_respawn
            .load(Ordering::SeqCst)
            .then_some(super::profile_respawn::PROFILE_CHANGED);
        let quiet_pending =
            session.respawn_when_quiet.load(Ordering::SeqCst).then_some("restart when quiet");
        extras.push(("respawnPending", json!(profile_pending.or(quiet_pending))));
        // The usage rules it breaks (`usage_warnings.rs`), read from `usageStats` in `render_row`.
        let limits = *self.usage_limits.lock().unwrap_or_else(|e| e.into_inner());
        RowInputs { summary, extras, notice, with_tools, limits }
    }

    /// `change_row`: the record the row follows (`session_change_summary`), so it carries the
    /// time breakdown only when owed.
    fn summary_with_tools(
        &self,
        session: &Session,
        with_tools: bool,
        change_row: Option<u64>,
    ) -> Value {
        self.live_row_value(session, with_tools, change_row)
    }

    pub fn session_detail(&self, session: &Session) -> Value {
        // Session Info/attach is the explicit opt-in for the journal-backed chart. It restores the
        // saved fold in the background, never reads the whole journal: this read answers without it.
        self.start_time_breakdown_seed(session);
        let m = session.meta_shared();
        let mut v = self.session_summary(session);
        // Its permission modes (`permission_modes.rs`): the phone's Mode picker reads them.
        v.set("modes", super::permission_modes::of_session(&m).unwrap_or(Value::Null));
        let mut options = m.config_options.as_deref().cloned().unwrap_or(Value::Null);
        super::meta_effort::synthetic_options(&m, &mut options);
        v.set("configOptions", options);
        v.set("models", m.models.clone().unwrap_or(Value::Null));
        v.set("agentInfo", m.agent_info.clone().unwrap_or(Value::Null));
        v.set("agentCapabilities", m.agent_capabilities.clone().unwrap_or(Value::Null));
        v.set("usage", m.usage.clone().unwrap_or(Value::Null));
        v.set("goal", m.goal.as_ref().map(crate::goal::GoalState::to_value).unwrap_or(Value::Null));
        // What the context holds by category, as Claude Code's /context says after each turn.
        v.set("contextBreakdown", m.context_breakdown.as_deref().cloned().unwrap_or(Value::Null));
        // The account's plan usage limits, as Claude Code's rate_limit_event last said them.
        v.set("usageLimits", m.usage_limits.clone().unwrap_or(Value::Null));
        // The `/status` card's machine, sign-in, route and settings (`session_status.rs`): this
        // daemon's, so a peer's chat names the peer's own. `machine`, never `host`: a client
        // reads `host` as "runs on another machine".
        v.set("machine", json!(crate::pairing::machine_name()));
        let argv = m.spawn_argv.as_ref().unwrap_or(&m.harness_argv);
        let profile_env = session.launch_env.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let in_profile = |k: &str| profile_env.as_ref().is_some_and(|env| env.contains_key(k));
        if let Some(facts) = crate::session_status::facts(&m.id, &m.cwd, argv, in_profile) {
            v.set("authSource", json!(facts.auth_source));
            v.set("route", json!(facts.route));
            v.set("settingsSources", json!(facts.settings));
            // No plan limits to report (an API key, a cloud provider): the card hides the row.
            if !facts.plan_limits && m.usage_limits.is_none() {
                v.set("usageLimitsApply", json!(false));
            }
        } else if let Some(label) = google_auth_source(m.family.as_deref().unwrap_or(&m.harness)) {
            // Gemini CLI and Antigravity: the Google account the chat runs as, which the picker's
            // Account row names (Leo, 2026-11-30: "i have a couple google accounts so idk which
            // one this is supposed to be"). `signInName` shows the part before the parentheses.
            v.set("authSource", json!(label));
        }
        // The newest command list: a client that has it needs no read of the log for it.
        if let Some(commands) = &m.available_commands {
            v.set("availableCommands", Value::clone(commands));
        }
        v.set("forkSeq", json!(m.fork_seq));
        // A fork of a subagent: the chat and the subagent whose conversation it holds
        // (`fork_subagent.rs`), the pane's "subagent of" line.
        if let Some(of) = &m.fork_of_subagent {
            v.set("forkOf", json!(of));
        }
        v.set("rulesJson", m.permission_rules.clone().unwrap_or(Value::Null));
        // The folder's HEAD when the session started (`git_state.rs`); its
        // `gitBranch` is the summary's, the branch checked out now.
        v.set("gitHead", json!(m.git_head));
        // What the session's turns cost together (`turn_usage.rs`).
        v.set("totals", json!(m.totals));
        // What this chat keeps in acpmux's store, as the last store pass measured it
        // (`session_store.rs`): a quiet status for Session Info, never a notice in the chat.
        v.set("store", crate::session_store::session_json(&session.id));
        // The sub-session limits in force and where each comes from (`subsessions.rs`).
        v.set("subsessionLimits", self.subsession_limits_value(&m));
        let mut pending = session.permissions.lock().unwrap().pending_records();
        for p in &mut pending {
            p["personInstance"] = Value::String(self.person.instance().to_owned());
        }
        v.set("pending", Value::Array(pending));
        // A moved chat that runs here while its earlier history still arrives
        // (`transfer_history.rs`): usable now, not yet fully here.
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

    /// `_acpmux/status`'s reply, shared by the callers that ask together and never older than
    /// the request (`views/status_share.rs`).
    pub async fn status(&self) -> Value {
        status_share::of(self).run(|| self.status_built()).await
    }

    async fn status_built(&self) -> Value {
        let loading = !self.store_loaded() || !self.startup_complete();
        let low = self
            .config
            .read()
            .await
            .disk_low_bytes
            .unwrap_or(crate::recovery::DISK_LOW_DEFAULT_BYTES);
        // Only the sessions that are not closed: a close ends a session's agent and its turn
        // before its status (`Hub::live_session_handles`), so the closed ones hold no agent and
        // none is stuck. Status costs the same beside 11k closed chats as beside none.
        let sessions = self.indexed_live_sessions();
        let (all, live_ids) = self.session_counts();
        let (host_pressure, disk, agents) = tokio::join!(
            within_status_budget(async {
                if loading { Value::Null } else { self.host_pressure_status().await }
            }),
            // The space of acpmux's disk, `disk.low` with what to free under the floor. Blocking
            // (statvfs and a bounded, cached folder walk), so off the async workers.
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
        // Counts that missed the budget are null, never 0: readers take a missing count as busy
        // (`RemoteAgentDaemon.idleForKeyedRestart`) and say nothing of other builds.
        let (live, other_build) =
            agents.map_or((Value::Null, Value::Null), |(l, o)| (json!(l), json!(o)));
        let stuck: Vec<Value> = sessions
            .iter()
            // Read in place: a whole `SessionMeta` clone per live chat on every status was most
            // of this scan, and nearly no chat is stuck.
            .filter_map(|s| {
                let m = s.meta_shared();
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
            // The wire ABI range this build serves (`protocol/range.rs`), and what the last
            // update of this host's binary did (`update_inventory.rs`): the version inventory
            // NOW reads per host through the census (`acpmux_lag`).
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
            // Chats out of memory as compact rows now, and evictions and rehydrations since the
            // start (`evict.rs`; all 0 while `ACPMUX_EVICT_IDLE_SECS` is 0).
            "evicted": evicted,
            // The closed rows `_acpmux/sessions` lists with no filter, counted with no row built
            // (`Hub::closed_listed`): `acpmux ls` counts them on its hidden line while it reads
            // only the live view (agent service v2, row 7b). Not one snapshot with that read.
            "closedListed": closed.all,
            // Of those, the peers' and hub machines' (decision 213): the v2 list holds no closed
            // row of another machine, so `ls --all` and the other forms that walk the whole view
            // read v1 while this is not 0.
            "closedRemoteListed": closed.remote,
            "pid": std::process::id(),
            // Its own executable, and whether it runs as `cmux-tui acp …`, so a
            // client (host enroll) tells which program runs it without scanning
            // processes. Never its command line: `--token` is on it.
            "exe": std::env::current_exe().ok().map(|e| e.to_string_lossy().into_owned()),
            "runsAsCmuxTuiAcp": runs_as_cmux_tui_acp(std::env::args_os()),
            // Whether that executable is a stable install, and why not (`runner-work`, `temp`,
            // `build-tree`): reach, lane-place and `host ls` flag a daemon that a runner's
            // cleanup can delete (`daemon/exe_path.rs`).
            "exeStable": exe_unstable.is_none(),
            "exeUnstable": exe_unstable,
            "startedAt": self.started_at,
            // How many restarts this pid came through as an exec in place (`daemon/handoff.rs`):
            // 0 on a normal start. `daemon restart` waits for it to grow.
            "handoffs": crate::daemon::handoffs(),
            // What kind of device this machine is (`cmux-device-kind`), so the app draws This
            // Mac with its own glyph (a Mac mini as a Mac mini) beside the peers' `health.device`.
            // The kind its person chose, else its hardware's (`cmux-device-kind` shown_kind).
            "device": cmux_device_kind::shown_kind().as_str(),
            "deviceSymbol": cmux_device_kind::shown_kind().symbol(),
            // Whether this run holds a person key, and its id (`hub/person.rs`):
            // the app checks that a daemon it started with a key still runs.
            "personKey": self.person.has_key(),
            "personInstance": self.person.instance(),
            "home": crate::config::home(),
            // The supervisor contract's health: this daemon's owner record, today's stops and
            // their causes, and `restart-budget-exceeded` past the budget (`daemon/supervision.rs`).
            "supervisor": crate::daemon::supervision::status(&crate::config::home()),
            "userHome": dirs::home_dir(),
            "socket": crate::config::socket_path(),
            "store": cfg.store,
            "sessions": all,
            // Messages handed to this daemon that are not delivered yet (`outbox.rs`):
            // `acpmux ls` says so, `acpmux send --status` lists them.
            "outboxPending": self.outbox_unsettled(),
            // Its counters and gauges (`outbox_stats.rs`): `acpmux ls` ends with them.
            "outboxStats": self.outbox.stats(),
            // The lock bridge (`hub/lock_bridge.rs`): this Mac's screen lock, whether
            // `sessions.keepAwakeWhenLocked` is on, and whether it holds idle sleep off now.
            "lockBridge": super::lock_bridge::state(),
            // Each host's last shadow admission verdict (`shadow_admission.rs`): what a
            // pressure-aware admission would say. Nothing is deferred on it.
            "shadowAdmission": crate::shadow_admission::last_verdicts(),
            "liveAgents": live,
            // Live agent hosts still on another build than this one (`views/host_build.rs`).
            "hostsOnOtherBuilds": other_build,
            // The idle policy and what the chats cost now: resident, busy, what a lane cap
            // counts, hibernated (`residency.rs`, versioned `v`).
            "residency": self.residency_status(&sessions),
            "stuckSessions": stuck,
            "disk": disk,
            // macOS: whether this daemon's agents can read the login keychain
            // (`daemon/login_session.rs`); absent elsewhere.
            "loginSession": daemon_login_session(),
            // macOS: what the last health check after a failed turn found (`login_session::ended`):
            // the ended login's sessions, `{ended: false}`, or null before any check. Never asked here.
            "loginSessionEnded": daemon_login_session_ended(),
            // macOS: the GUI login this daemon runs in (its audit session id), null for an ssh
            // login. The app hands off a daemon whose GUI login is not the app's own.
            "guiSession": daemon_gui_session(),
            "ownHome": crate::daemon::login_placement::own_home(
                &crate::config::home(),
                &crate::config::default_home()
            ),
            // `deny`: this daemon starts no agent process (cx-9ettq).
            "agentLaunch": crate::launch_policy::status_word(),
            // Hidden pre-created sessions; never counted above.
            "pool": self.pool_view_json(),
            // New agents outlive this daemon (agent hosts): a restart for an
            // update keeps them running.
            "agentHosts": self.agent_hosts_enabled(),
            "harnesses": cfg.harnesses.keys().collect::<Vec<_>>(),
            "defaultHarness": cfg.default_harness,
            "permissionPolicy": cfg.permission_policy.to_string(),
            "peers": self.peers(),
            // This daemon's scale-up: idle, adding or cooling, and the last run's outcome
            // (`fleet_elastic.rs`, version 1).
            "scaleUp": super::admission_scale_up::ScaleUp::daemon().status(std::time::Instant::now()),
            "remoteSessions": self.remote_sessions.read().len(),
            "openWaits": self.open_waits.load(Ordering::SeqCst),
            // Messages this daemon sent near the per-message cap, or refused over it
            // (`wire_size.rs`): the next one too large to send is seen coming.
            "largeMessages": crate::wire_size::global().status(),
            // The session list each client is sent, by its name (`list_bytes.rs`).
            "listReplies": crate::list_bytes::global().status(),
            // Startup phases, memory, list rebuilds and each connection's queued bytes
            // (`gauges.rs`, `server/queue_gauge.rs`): atomics and short locks no request holds.
            "gauges": ({
                let mut gauges = crate::server::queue_gauge::daemon_status();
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
            // The Chief home the built-in Chief presets use (`config/chief_builtins.rs`),
            // from this daemon's own environment; the app hands off a Chief-home
            // daemon that lacks it.
            "chiefMuxHome": crate::config::chief_builtins::Context::current().chief_home,
            // The host's CPU and RAM budget and this daemon's share of the load (`host_load.rs`).
            "host_pressure": host_pressure,
            // Each session scope's memory, CPU, IO and disk budget and its use, versioned
            // (`session_budget.rs`, `hub/session_budget_watch.rs`).
            "sessionBudgets": super::session_budget_watch::status(),
            // How typing wakes of a paused peer's machine ended: sent with their lead, or a
            // draft never sent (`compose_wake.rs`, RFD 0072's parallel start).
            "composeWakes": crate::compose_wake::status(),
            // The fleet hold while it holds (`session_hold.rs`): who set it, until when, how
            // many chats it holds. A hold nobody saw idled a host's chats (2026-11-25).
            "fleetHold": self.fleet_hold_shown(),
        })
    }
}

/// The longest `status` waits on any one reading that may wait. Under the app lookup's first
/// 5 s ask (`AgentPaneHost.lookupStatusAttempts`) with room for the reply.
// timeout: a reading past it is reported null, never an error; status itself always answers.
pub(crate) const STATUS_READING_BUDGET: std::time::Duration = std::time::Duration::from_secs(1);

/// `reading`, or None when it misses [`STATUS_READING_BUDGET`].
async fn within_status_budget<T>(reading: impl std::future::Future<Output = T>) -> Option<T> {
    tokio::time::timeout(STATUS_READING_BUDGET, reading).await.ok()
}

/// The chats whose agent runs, and those of them on a host of another build. Never waits on a
/// chat's child lock: a start or a detach holds it while its agent starts or ends (`detach_child`
/// through the agent's kill), and every pane's handshake asks status (`AgentPaneHost` lookup), so
/// one chat ending slowly drew "Waiting for the agent service" in every pane (cmuxterm-hq#8489).
/// A held lock is an agent starting or ending: live, as the idle reaper counts it (`idle.rs`), its
/// build read on the next status.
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

/// Whether a command line runs `cmux-tui acp …` (a cmux session daemon, or
/// enroll's `~/.local/bin/acpmux` link to a cmux-tui), not `acpmux …`.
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

/// A row gathered by `Hub::row_inputs`: what `render_row` turns into the row, compared whole
/// so a cached row is reused only when every input is the same (`live_rows.rs`).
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

    /// Leo, 2026-11-11: "why are only some chats forkable". A Claude Code profile under its own
    /// family name forks through any turn, as `fork.rs` does by kind; an ACP agent that is not
    /// Codex forks only at its end. The summary says which.
    #[test]
    fn a_claude_code_profile_under_any_family_forks_every_turn() {
        let mut config: crate::config::Config = serde_json::from_value(json!({"harnesses": {
            "my-claude": {"argv": ["my-claude"], "kind": "claude-stdio", "family": "my-claude"},
            "codex": {"argv": ["codex-acp"]},
            "opencode": {"argv": ["opencode", "acp"], "family": "opencode"},
        }}))
        .unwrap();
        config.store.mode = crate::config::StoreMode::Memory;
        let hub = crate::hub::Hub::new(config, Box::new(crate::store::MemoryStore::default()));
        assert_eq!(hub.forks_any_turn(&meta("my-claude")), Some(true));
        assert_eq!(hub.forks_any_turn(&meta("codex")), Some(true));
        assert_eq!(hub.forks_any_turn(&meta("opencode")), Some(false));
        assert_eq!(hub.forks_any_turn(&meta("gone")), Some(false));
    }

    /// A summary built while the configuration is being written (a default-permissions change
    /// emits session events under the write lock) says nothing, never false: false would take
    /// Fork and Edit off every earlier message of a Claude or Codex chat until the next summary.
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

/// `true` when this daemon runs in the user's login session (its agents read the
/// login keychain), `false` when it does not, `"unknown"` when its security session
/// could not be read; null off macOS.
fn daemon_login_session() -> Value {
    #[cfg(target_os = "macos")]
    return match crate::daemon::login_session::in_login_session() {
        Some(here) => Value::Bool(here),
        None => Value::String("unknown".into()),
    };
    #[cfg(not(target_os = "macos"))]
    Value::Null
}

/// The audit session id of the GUI login this daemon runs in, current or ended; null for an ssh
/// login, when it cannot be read, and off macOS. One `SessionGetInfo` call, no subprocess.
fn daemon_gui_session() -> Value {
    #[cfg(target_os = "macos")]
    return crate::daemon::login_session::own_gui_session_id().map_or(Value::Null, |id| json!(id));
    #[cfg(not(target_os = "macos"))]
    Value::Null
}

/// `{"daemonSession", "loginSession", "checkedAtMs"}` when the last health check found this
/// daemon's login ended, `{"ended": false, "checkedAtMs"}` when it found the login current,
/// null before any check that could read both sessions, and off macOS.
fn daemon_login_session_ended() -> Value {
    #[cfg(target_os = "macos")]
    return match crate::daemon::login_session::last_checked() {
        Some(c) => match c.ended {
            Some(e) => {
                json!({"daemonSession": e.daemon, "loginSession": e.login, "checkedAtMs": c.at_ms})
            }
            None => json!({"ended": false, "checkedAtMs": c.at_ms}),
        },
        None => Value::Null,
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

/// The `/status` sign-in line of a Gemini CLI or Antigravity chat: its Google account's email,
/// with how many others this machine has signed in to; None for any other harness.
fn google_auth_source(family: &str) -> Option<String> {
    use crate::agent_login::{Agent, Cli, google_account};
    let agent = match family {
        "antigravity" => Agent::Antigravity,
        "gemini" => Agent::Gemini,
        _ => return None,
    };
    let cli = Cli::default();
    google_account::auth_source(&cli, agent)
}

/// The icon of a Cloud v2 chat that set none: its agent's mark. Such a chat is a session of the
/// `cloud-v2` bridge harness, whose model ids name the agent the machine runs
/// (`claude/claude-opus-5-5`, `codex/default`), so the tab, the sidebar row and the chat lists draw
/// Claude or Codex as they do for the current Cloud, never the bridge profile's own monogram. None
/// for any other harness, and until the chat's model names a known agent.
fn cloud_v2_agent_icon(m: &SessionMeta) -> Option<crate::session_icon::SessionIcon> {
    if m.harness != crate::config::CLOUD_V2_PROFILE {
        return None;
    }
    let model = crate::hub::model_options::current_model(m)?;
    cloud_v2_agent_brand(&model).map(|brand| crate::session_icon::SessionIcon::Brand {
        brand: brand.to_owned(),
        source: "session".to_owned(),
    })
}

/// The agent a Cloud v2 model id names (`<agent>/<model>`), when it is one Cloud v2 runs.
fn cloud_v2_agent_brand(model: &str) -> Option<&'static str> {
    let (agent, rest) = model.split_once('/')?;
    if rest.is_empty() {
        return None;
    }
    ["claude", "codex"].into_iter().find(|known| *known == agent)
}

#[cfg(all(test, acpmux_tests_hub))]
mod cloud_v2_agent_icon_tests {
    use super::cloud_v2_agent_brand;

    #[test]
    fn a_cloud_v2_model_id_names_its_agent() {
        assert_eq!(cloud_v2_agent_brand("claude/claude-opus-5-5"), Some("claude"));
        assert_eq!(cloud_v2_agent_brand("codex/default"), Some("codex"));
        assert_eq!(cloud_v2_agent_brand("claude-opus-5-5"), None);
        assert_eq!(cloud_v2_agent_brand("gemini/pro"), None);
        assert_eq!(cloud_v2_agent_brand("claude/"), None);
    }
}

/// The person's unsent text (`set_composer_draft`): the summary's `hasDraft`, which an idle app
/// update waits for, and what a census's `activeOnly` keeps an idle chat for (`page_first.rs`).
pub(super) fn has_draft(m: &SessionMeta) -> bool {
    m.composer_draft.as_deref().is_some_and(|d| !d.trim().is_empty())
}
