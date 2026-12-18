//! Part of `Hub`; see `hub/mod.rs`. What a running turn does right now, one
//! line, for a parent session that reports its sub-sessions' progress
//! (`get_session`'s `doing`) and for any client's summary (`turn.activity`).
//!
//! The turn's latest tool call titles it ("Run cargo test -p acpmux"). It
//! lives on the running turn only (`TurnInfo`) and ends with it, so a finished
//! turn never reads as still doing its last tool. It is kept masked before its cut
//! (`secret_scan`): a tool call's title is often a command with its
//! arguments, and every view of the summary shows it (the app's sidebar row,
//! `acpmux ls --fields turn.activity`, the sub-session tools), so a secret in
//! it, or across the cut, leaves no head anywhere.
//!
//! The turn also keeps the ids of its tool calls in flight (started, not yet
//! completed or failed): a turn with none, whose model has been quiet for
//! `stalledTurnMs`, has stalled (`stalled_since`). A long build in one tool
//! call is in flight, so it never stalls. Those in flight that run a known build
//! or test (`host_load::heavy_of_tool`) say so: the machine's load sample reads
//! them from `daemon status` (`host_pressure.heavy`) instead of scanning processes.
//!
//! Each call in flight keeps when it started, its masked title and the bound it declared
//! (`rawInput.timeout`, ms, as Claude Code's Bash sends): the oldest of them is the turn's
//! `wchan` (RFD 0179 idea 12), what the turn sleeps on, read with no agent cooperation. A call
//! still in flight past its declared bound stalls the turn from that bound (idea 15): the
//! harness should have ended it, so a long build stalls only once it outlives its own timeout
//! (by [`PAST_BOUND_GRACE_MS`]).

use super::*;

/// Longest activity kept, in characters.
const ACTIVITY_CHARS: usize = 160;
/// Most tool-call ids a turn keeps in flight; calls past it are counted (`open_past_cap`).
const MAX_OPEN_TOOLS: usize = 256;

/// What a running turn does now (`TurnInfo::doing`), one line each.
#[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize)]
pub struct TurnActivity {
    /// Its latest tool call's title, masked. None until it calls one.
    pub activity: Option<String>,
    /// The ids of its tool calls in flight.
    pub open_tools: std::collections::BTreeSet<String>,
    /// How many tool calls started past [`MAX_OPEN_TOOLS`] are in flight, by count, not id: the
    /// end of a call whose id isn't kept ends one of them.
    pub open_past_cap: usize,
    /// The tool calls of [`Self::open_tools`] that run a known build or test, by id.
    pub open_heavy: std::collections::BTreeMap<String, crate::host_load::Heavy>,
    /// How many tool calls this turn started (`usage_share.rs`), each counted once.
    pub tool_calls: u32,
    /// The tool calls of [`Self::open_tools`] by id: when each started, its title, its bound.
    pub open_calls: std::collections::BTreeMap<String, OpenCall>,
    /// Its model answered: a sign of it at work other than its harness's own API error
    /// (`tap.rs` `harness_error`). A capacity wait before the turn is over (`capacity_wait.rs`).
    #[serde(skip)]
    pub answered: bool,
    /// Whether the model is actively streaming thought chunks (`agent_thought_chunk`), cleared
    /// once assistant text or a tool call begins (`steer_hold.rs`).
    #[serde(skip)]
    pub thinking: bool,
}

/// A tool call in flight: what [`TurnActivity::wchan`] reports.
#[derive(Debug, Clone, Default, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct OpenCall {
    /// When acpmux first saw it, ms since the epoch.
    pub started_at: u64,
    /// Its latest title, masked and cut like [`TurnActivity::activity`]; None while untitled.
    pub title: Option<String>,
    /// The bound it declared at its start (`rawInput.timeout`, ms); None when it declared none.
    pub bound_ms: Option<u64>,
}

impl TurnActivity {
    /// Notes a `tool_call` or `tool_call_update` in `update`: in flight until it completes or fails.
    #[cfg(test)]
    fn note_tool(&mut self, update: &Value) {
        self.note_tool_at(update, 0);
    }

    /// [`Self::note_tool`], the call seen at `at` (ms).
    fn note_tool_at(&mut self, update: &Value, at: u64) {
        let kind = update.get("sessionUpdate").and_then(Value::as_str);
        let Some(id) = update.get("toolCallId").and_then(Value::as_str) else { return };
        if !matches!(kind, Some("tool_call" | "tool_call_update")) {
            return;
        }
        let status = update.get("status").and_then(Value::as_str);
        if matches!(status, Some("completed" | "failed")) {
            self.open_heavy.remove(id);
            self.open_calls.remove(id);
            if !self.open_tools.remove(id) {
                self.open_past_cap = self.open_past_cap.saturating_sub(1);
            }
            return;
        }
        self.note_open(id, kind, status);
        if self.open_tools.contains(id) {
            let call = self
                .open_calls
                .entry(id.to_owned())
                .or_insert_with(|| OpenCall { started_at: at, ..Default::default() });
            if let Some(title) = activity_of(update) {
                call.title = Some(title);
            }
            if let Some(bound) = update.pointer("/rawInput/timeout").and_then(Value::as_u64) {
                call.bound_ms = Some(bound);
            }
        }
        // Its command may come with the call or in a later update (a call named early).
        if self.open_tools.contains(id)
            && let Some(heavy) = crate::host_load::heavy_of_tool(update)
        {
            self.open_heavy.insert(id.to_owned(), heavy);
        }
    }

    /// A new call, or an update that says it runs, is in flight; an update with no status changes
    /// nothing.
    fn note_open(&mut self, id: &str, kind: Option<&str>, status: Option<&str>) {
        if status.is_none() && kind != Some("tool_call") || self.open_tools.contains(id) {
            return;
        }
        if self.open_past_cap == 0 && self.open_tools.len() < MAX_OPEN_TOOLS {
            self.open_tools.insert(id.to_owned());
            self.tool_calls = self.tool_calls.saturating_add(1);
        } else if kind == Some("tool_call") {
            // Past the cap only a new call counts: an update may be for a call already counted.
            self.open_past_cap += 1;
            self.tool_calls = self.tool_calls.saturating_add(1);
        }
    }

    /// Notes `update`'s activity and tool calls (`Hub::note_activity`; an adopted host's turn,
    /// rebuilt from the log, `hosts.rs`).
    pub(super) fn note(&mut self, update: &Value, at: u64) {
        if matches!(
            update.get("sessionUpdate").and_then(Value::as_str),
            Some("tool_call" | "tool_call_update")
        ) {
            self.note_tool_at(update, at);
        }
        if let Some(title) = activity_of(update) {
            self.activity = Some(title);
        }
    }

    /// What the turn sleeps on: its oldest tool call in flight, with its id (ties: the lower id).
    pub(super) fn wchan(&self) -> Option<(String, OpenCall)> {
        self.open_calls
            .iter()
            .min_by_key(|(id, c)| (c.started_at, (*id).clone()))
            .map(|(id, c)| (id.clone(), c.clone()))
    }

    /// [`TurnActivity::wchan`] as the row `turn.wchan` and the death record show.
    pub(super) fn wchan_row(&self) -> Option<crate::protocol::session::Wchan> {
        self.wchan().map(|(id, c)| crate::protocol::session::Wchan {
            tool_call_id: id,
            title: c.title,
            started_at: c.started_at,
            bound_ms: c.bound_ms,
        })
    }

    /// Since when a call in flight has been past the bound it declared, plus [`PAST_BOUND_GRACE_MS`],
    /// by `now`: the earliest such time at or before `now`; None while every call is within it.
    /// The harness should have ended such a call, so the turn waits on nothing that will answer.
    pub(super) fn past_bound_since(&self, now: u64) -> Option<u64> {
        self.open_calls
            .values()
            .filter_map(|c| {
                Some(c.started_at.saturating_add(c.bound_ms?).saturating_add(PAST_BOUND_GRACE_MS))
            })
            .filter(|due| *due <= now)
            .min()
    }

    /// Whether a tool call of the turn is in flight.
    pub(super) fn tool_in_flight(&self) -> bool {
        !self.open_tools.is_empty() || self.open_past_cap > 0
    }
}

/// The activity in a tool call `update` (a `session/update`'s `update`): its
/// title, masked and then cut to [`ACTIVITY_CHARS`] (`session::masked_preview`).
/// A tool call without a title says nothing new; an update to an existing
/// call counts only when it retitles it.
pub(super) fn activity_of(update: &Value) -> Option<String> {
    match update.get("sessionUpdate").and_then(Value::as_str)? {
        "tool_call" | "tool_call_update" => update["title"]
            .as_str()
            .map(|t| super::session::masked_preview(t, ACTIVITY_CHARS))
            .filter(|t| !t.is_empty()),
        "session_info_update" => model_retry_of(update),
        _ => None,
    }
}

/// A harness retrying a refused model call (`_meta.acpmux.modelRetry`, Claude Code's `api_retry`,
/// `claude_stdio/inbound.rs`), as the turn's activity: "Model retrying: 429 rate_limit (attempt 3
/// of 10)". A turn that only retries otherwise reads as running with no activity at all.
fn model_retry_of(update: &Value) -> Option<String> {
    let retry = update.pointer("/_meta/acpmux/modelRetry")?;
    let mut said = String::from("Model retrying:");
    if let Some(status) = retry["errorStatus"].as_u64() {
        said.push_str(&format!(" {status}"));
    }
    if let Some(error) = retry["error"].as_str().filter(|e| !e.is_empty()) {
        said.push_str(&format!(" {error}"));
    }
    if said.ends_with(':') {
        said.push_str(" refused");
    }
    match (retry["attempt"].as_u64(), retry["maxRetries"].as_u64()) {
        (Some(a), Some(m)) => said.push_str(&format!(" (attempt {a} of {m})")),
        (Some(a), None) => said.push_str(&format!(" (attempt {a})")),
        _ => {}
    }
    Some(super::session::masked_preview(&said, ACTIVITY_CHARS))
}

/// How long past its declared bound a call in flight may run before it stalls its turn: the
/// harness's own kill and its `completed` update may land a little late.
pub(super) const PAST_BOUND_GRACE_MS: u64 = 2 * 60 * 1000;

/// Since when a running turn that started at `started_at` has stalled, or None: its model's last
/// sign was at `heard_at` (0: none; the prompt counts as one), no tool call is in flight
/// (`in_flight`), and it has been quiet `after` ms or more by `now` (module docs). A call in flight
/// past the bound it declared stalls it too, from that bound (`past_bound`, RFD 0179 idea 15).
pub(super) fn stalled_since(
    started_at: u64,
    heard_at: u64,
    in_flight: bool,
    now: u64,
    after: Option<u64>,
    past_bound: Option<u64>,
) -> Option<u64> {
    let quiet_since = started_at.max(heard_at);
    let quiet = after
        .filter(|after| !in_flight && now.saturating_sub(quiet_since) >= *after)
        .map(|_| quiet_since);
    match (quiet, past_bound) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (a, b) => a.or(b),
    }
}

impl Hub {
    /// Notes `update`'s activity and tool calls on the running turn. Nothing while no turn
    /// runs: an update after the turn ended does not outlive it.
    pub(super) fn note_activity(&self, session: &Session, update: &Value) {
        let kind = update.get("sessionUpdate").and_then(Value::as_str);
        let retry = update.pointer("/_meta/acpmux/modelRetry").is_some();
        if matches!(kind, Some("agent_thought_chunk" | "agent_message_chunk")) {
            let track_hold = super::steer_end::has_held_steers()
                || (session.steering.load(std::sync::atomic::Ordering::Relaxed)
                    && !session.backgrounds_work.load(std::sync::atomic::Ordering::Relaxed));
            if !track_hold {
                return;
            }
            let flush = {
                let mut turn = session.turn.lock().unwrap_or_else(|e| e.into_inner());
                let Some(turn) = turn.as_mut() else {
                    return;
                };
                if kind == Some("agent_thought_chunk") {
                    turn.doing.thinking = true;
                    false
                } else {
                    turn.doing.thinking = false;
                    !turn.doing.tool_in_flight()
                }
            };
            if flush && super::steer_end::has_held_steers() {
                super::steer_end::flush_held_steers(
                    &session.id,
                    super::steer_end::FlushReason::Flush,
                );
            }
            return;
        }
        if !matches!(kind, Some("tool_call" | "tool_call_update")) && !retry {
            return;
        }
        let yielded = {
            let mut turn = session.turn.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(turn) = turn.as_mut() {
                let was_in_flight = turn.doing.tool_in_flight();
                turn.doing.thinking = false;
                turn.doing.note(update, crate::store::now_ms());
                was_in_flight && !turn.doing.tool_in_flight()
            } else {
                false
            }
        };
        if yielded && super::steer_end::has_held_steers() {
            super::steer_end::flush_held_steers(&session.id, super::steer_end::FlushReason::Flush);
        }
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "activity_tests.rs"]
mod tests;
