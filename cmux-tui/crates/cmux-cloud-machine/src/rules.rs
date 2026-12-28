//! The rules a Cloud machine session follows over its record (`CloudMachineSession.listed`,
//! `applyRecord`, `connect`), the start-chat plan's machine entries, and a new machine's default
//! name.

use std::collections::HashSet;
use std::fmt::Write as _;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use crate::record::{Machine, Status};

/// This list read's `record` taken over `current`, the session's copy. A connect since the read
/// began (`connected_since_read`: a click's, which starts a paused machine) is newer than the
/// answer, so a record that is not live keeps `current`'s live status, pause reason and running
/// start, and takes the record's other fields.
pub fn listed(record: &Machine, current: &Machine, connected_since_read: bool) -> Machine {
    let mut accepted = record.clone();
    accepted.environment_id = accepted.environment_id.or_else(|| current.environment_id.clone());
    if current.status.is_live() && !record.status.is_live() && connected_since_read {
        accepted.status = current.status;
        accepted.pause_reason = current.pause_reason;
        accepted.running_since = current.running_since;
    }
    accepted
}

/// What a session does when a record replaces one whose status was `previous`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum Edge {
    /// Suspend its link: the machine is no longer live.
    Suspend,
    /// Connect it: the machine became live.
    Connect,
    /// Retry a machine whose daemon answers only now.
    Retry,
}

/// `record`'s edge over `previous`; `was_resuming`: that one showed a pending resume;
/// `connected`: the session's daemon has a connection. None: nothing to do.
pub fn edge(
    record: &Machine,
    previous: Status,
    was_resuming: bool,
    connected: bool,
) -> Option<Edge> {
    if previous.is_live() && !record.status.is_live() {
        return Some(Edge::Suspend);
    }
    if !previous.is_live() && record.status.is_live() {
        return Some(Edge::Connect);
    }
    // A read can report running while the resume still awaits acknowledgement: clearing its
    // overlay is a second live edge.
    if was_resuming && record.pending_change.is_none() && record.status.is_live() && !connected {
        return Some(Edge::Connect);
    }
    // A new machine is live while it provisions, but its daemon answers only once it runs.
    if matches!(previous, Status::Starting | Status::Provisioning)
        && record.status == Status::Running
        && !connected
    {
        return Some(Edge::Retry);
    }
    None
}

/// Who asked for a connect.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Origin {
    User,
    Script,
}

/// Whether a pending change holds back a connect from `origin`: a person's app-link connect runs
/// through `starting`, which a passive typing wake reads too (cmux#34974); a pause, a delete and
/// every legacy link keep the strict hold.
pub fn holds_connect(machine: &Machine, origin: Origin, app_link: bool) -> bool {
    let shown = machine.shown_status();
    shown.is_changing() && !(origin == Origin::User && app_link && shown == Status::Starting)
}

/// What a person's resume does with `record` while it waits to dial (`waiting`, cmux#66354): the
/// start's answer comes after the provider call, often after the guest already runs (30 s pauses:
/// answered p50 4.8 s and up to 23 s, running 3.1 s), so the app link dials on the first record that
/// reads the machine started (`starting` or `running`) instead of on that answer; the relay parks the
/// connect until the guest registers. A record the platform still reads paused keeps waiting, since a
/// dial there is refused (`cloud.machine.paused`); one whose resume settled elsewhere (no change
/// shown, not started: a rolled-back start) stops waiting without a dial.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
pub struct ResumeDial {
    pub dial: bool,
    pub waiting: bool,
}

pub fn resume_dial(record: &Machine, waiting: bool) -> ResumeDial {
    let started = matches!(record.status, Status::Starting | Status::Running);
    let waits = waiting && !started && record.shown_status().is_changing();
    ResumeDial { dial: waiting && started, waiting: waits }
}

/// The ids of the store's `machines` the account's list did not name (`listed`): made since,
/// kept for a pin (the plan's `stored`), never picked. Never one the server failed or is
/// removing, which may stay in the store after the list dropped it.
pub fn kept_for_pin(machines: &[Machine], listed: &[String]) -> Vec<String> {
    let listed_set: Option<HashSet<&str>> =
        (listed.len() > 16).then(|| listed.iter().map(String::as_str).collect());
    machines
        .iter()
        .filter(|machine| match &listed_set {
            Some(set) => !set.contains(machine.id.as_str()),
            None => !listed.contains(&machine.id),
        })
        .filter(|machine| {
            !matches!(machine.shown_status(), Status::Failed | Status::Destroyed | Status::Deleting)
        })
        .map(|machine| machine.id.clone())
        .collect()
}

/// This machine's entry in `cmux link start-chat plan`'s `machines` (cmux-tui
/// `link/start_chat_cli/pick.rs`): its id, title, shown status (so a change on its way shows)
/// and whether this app is connected to its daemon; its slug, maker and pause reason when known;
/// and `chats`, its chat tabs, which only a connected daemon can count.
pub fn start_chat_plan_entry(
    machine: &Machine,
    connected: bool,
    chats: Option<i64>,
) -> Map<String, Value> {
    let mut entry = Map::new();
    entry.insert("id".into(), json!(machine.id));
    entry.insert("title".into(), json!(machine.title()));
    entry.insert("status".into(), json!(machine.shown_status()));
    entry.insert("connected".into(), json!(connected));
    let optional = [
        ("slug", machine.slug.clone().map(Value::from)),
        ("environment", machine.environment_id.clone().map(Value::from)),
        ("created_by", machine.created_by.clone().map(Value::from)),
        ("pause_reason", machine.pause_reason.map(|reason| json!(reason))),
        ("chats", chats.map(Value::from)),
        // The machine's disk: a start that asked a larger size than it has is refused before any copy or clone.
        ("disk_mb", machine.size.as_ref().and_then(|size| size.storage_mb).map(Value::from)),
    ];
    for (key, value) in optional {
        if let Some(value) = value {
            entry.insert(key.into(), value);
        }
    }
    entry
}

/// The name a new machine gets when the person typed none: the first of `candidates` (the base
/// name, then the numbered names from 2) that no title in `taken` is. Titles compare trimmed
/// and case-insensitively, so a renamed "cloud machine" still counts. The app passes one
/// numbered name more than there are titles, so one is always free.
pub fn default_name(taken: &[String], candidates: &[String]) -> Option<String> {
    if taken.len() <= 32
        && taken.iter().all(|t| t.is_ascii())
        && candidates.iter().all(|c| c.is_ascii())
    {
        return candidates
            .iter()
            .find(|candidate| !taken.iter().any(|t| t.trim().eq_ignore_ascii_case(candidate)))
            .cloned();
    }
    let used: HashSet<String> = taken.iter().map(|title| title.trim().to_lowercase()).collect();
    candidates.iter().find(|candidate| !used.contains(&candidate.to_lowercase())).cloned()
}

/// The name a new machine made for a chat gets when the person typed none: `base` (the chat's
/// repo or folder name, [`crate::folder_name::base`]) when no title in `taken` is it, else
/// "`base` N" with the first free N from 2 ("cmux", "cmux 2"). Titles compare as in
/// [`default_name`]. Only new machines are named; an existing machine keeps its name.
pub fn folder_default_name(taken: &[String], base: &str) -> String {
    let base = base.trim();
    if taken.len() <= 32 && base.is_ascii() && taken.iter().all(|t| t.is_ascii()) {
        if !taken.iter().any(|t| t.trim().eq_ignore_ascii_case(base)) {
            return base.to_owned();
        }
        let mut candidate = String::with_capacity(base.len() + 8);
        for number in 2u64.. {
            candidate.clear();
            let _ = write!(candidate, "{base} {number}");
            if !taken.iter().any(|t| t.trim().eq_ignore_ascii_case(&candidate)) {
                return candidate;
            }
        }
        return base.to_owned();
    }
    let used: HashSet<String> = taken.iter().map(|title| title.trim().to_lowercase()).collect();
    let base_lower = base.to_lowercase();
    if !used.contains(&base_lower) {
        return base.to_owned();
    }
    let mut probe = String::with_capacity(base_lower.len() + 8);
    for number in 2u64.. {
        probe.clear();
        let _ = write!(probe, "{base_lower} {number}");
        if !used.contains(&probe) {
            return format!("{base} {number}");
        }
    }
    base.to_owned()
}

/// A new machine's default name: [`folder_default_name`] after `folder`'s repo or folder name
/// ([`crate::folder_name::read`]), else [`default_name`]'s numbered one when there is no folder
/// or it names nothing.
pub fn default_name_for(
    taken: &[String],
    candidates: &[String],
    folder: Option<&str>,
) -> Option<String> {
    folder
        .and_then(crate::folder_name::read)
        .map(|base| folder_default_name(taken, &base))
        .or_else(|| default_name(taken, candidates))
}

#[cfg(test)]
mod tests;
