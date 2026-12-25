//! Part of `Hub`; see `hub/mod.rs`. How this daemon's agent turns ended, as counts, for the Cloud
//! activity report (`daemon/cloud_activity.rs`): the staged rollout of a new build reads them
//! (cmux-platform `TurnEnds.ts`) before it widens the build to customers' machines. An update that
//! settled says the build runs, not that a chat on it still gets an answer.
//!
//! A start another device asked for and this machine refused has no turn, so it is counted on its
//! own, as a failed one of [`Kind::Device`]: that is how every such chat failed until cmux#88864.
//!
//! Counts and fixed words only: a kind of chat ([`Kind`]), how a turn ended, and a failure code of
//! [`CODES`] (any other is `other`). No chat, person, model or text is kept or sent. They live in
//! memory: `since`, when this daemon started, names the counts, so the Cloud adds a restarted
//! daemon's to the ones before it.

use crate::hub::*;
use std::collections::{BTreeMap, HashSet};

/// The failure codes a count names: `errorCode` or `errorKind` of a failed `turn_result`, or the
/// `detail` of one acpmux ended itself. The Cloud knows the same list.
const CODES: &[&str] = &[
    "account.disabled",
    "agent.exited",
    "auth.expired",
    "auth.signed_out",
    "claude_cloud_token_rejected",
    "credentials.needs_mac",
    "daemon.login_session_ended",
    "daemon.restarting",
    "disk.full",
    "disk.low",
    "gateway.login",
    "gateway.offline",
    "model.unrecognized",
    "model_not_found",
    OUTCOME_UNKNOWN,
    "peer.unreachable",
    crate::start_refusals::REASON,
    crate::start_refusals::START_REASON,
    "route.refused",
    outbox::FOLDER_MISSING,
    "spawn.failed",
    "stalled",
    "usage.limit",
    "version.incompatible",
];
const OTHER: &str = "other";
/// What the sandbox's keeper starts its lines with.
const KEEPER: &str = "remote sandbox keeper: ";
/// The turn of the daemon before, cut by its end: it is no first turn after this start.
const OUTCOME_UNKNOWN: &str = "outcome_unknown";
/// How a refusal that names no code starts, and its code: a chat whose folder is gone, and a
/// start `remote_sandbox.rs` refused (`Refused::error`).
const REFUSALS: &[(&str, &str)] = &[
    (outbox::FOLDER_MISSING, outbox::FOLDER_MISSING),
    ("remote chain refused", crate::start_refusals::REASON),
    ("remote start refused", crate::start_refusals::START_REASON),
];

/// Whose turn it was.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Kind {
    /// A chat another device started (`SessionMeta::remote_origin`).
    Device,
    Chat,
    /// The first turn after this daemon's start in a chat that was there before it.
    Resume,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct Ends {
    with_tokens: u64,
    without_tokens: u64,
    cancelled: u64,
    failed: BTreeMap<&'static str, u64>,
}

/// This daemon's counts.
#[derive(Debug)]
pub(super) struct TurnEnds {
    since: u64,
    /// Chats that ended a turn since `since`.
    seen: HashSet<String>,
    kinds: BTreeMap<Kind, Ends>,
}

impl TurnEnds {
    pub(super) fn new(since: u64) -> Self {
        Self { since, seen: HashSet::new(), kinds: BTreeMap::new() }
    }

    /// A turn of chat `id` ended with `result` (a `turn_result`).
    fn ended(&mut self, id: &str, created_at: u64, device: bool, result: &Value) {
        let text = |key: &str| result.get(key).and_then(Value::as_str);
        let cut = text("detail") == Some(OUTCOME_UNKNOWN);
        let first = !cut && self.seen.insert(id.to_owned());
        let kind = if first && created_at < self.since {
            Kind::Resume
        } else if device {
            Kind::Device
        } else {
            Kind::Chat
        };
        let ends = self.kinds.entry(kind).or_default();
        match text("status") {
            Some("completed") => {
                let wrote = result.get("outputTokens").and_then(Value::as_u64).unwrap_or(0) > 0;
                *(if wrote { &mut ends.with_tokens } else { &mut ends.without_tokens }) += 1;
            }
            Some("cancelled") => ends.cancelled += 1,
            _ => *ends.failed.entry(code_of(result)).or_default() += 1,
        }
    }

    /// A start another device asked for was refused with `error`. Only the refusals this machine
    /// makes itself, not a wrong folder or model name.
    fn start_refused(&mut self, error: &RpcError) {
        let reason = crate::start_refusals::reason(error.data.as_ref());
        let code = match code_of(&json!({"errorCode": reason, "error": error.message})) {
            // The sandbox passed its own test and then did not start the agent.
            OTHER if error.message.contains(KEEPER) => crate::start_refusals::REASON,
            OTHER => return,
            code => code,
        };
        *self.kinds.entry(Kind::Device).or_default().failed.entry(code).or_default() += 1;
    }

    /// The report's block, on build `build` (`<short hash> <date>`). None for a build with no
    /// hash: nothing could be counted for it.
    fn block(&self, build: &str) -> Option<Value> {
        let hash = build.split_whitespace().next()?;
        if !(7..=40).contains(&hash.len()) || !hash.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        let kinds: serde_json::Map<String, Value> = self
            .kinds
            .iter()
            .map(|(kind, e)| {
                let name = match kind {
                    Kind::Device => "device",
                    Kind::Chat => "chat",
                    Kind::Resume => "resume",
                };
                let ends = json!({"with_tokens": e.with_tokens, "without_tokens": e.without_tokens,
                    "cancelled": e.cancelled, "failed": e.failed});
                (name.to_owned(), ends)
            })
            .collect();
        Some(json!({"build": hash, "since": self.since, "kinds": kinds}))
    }
}

/// The fixed word for why a turn failed: never the agent's or the harness's own words.
fn code_of(result: &Value) -> &'static str {
    let error = result.get("error").and_then(Value::as_str).unwrap_or_default();
    ["errorCode", "errorKind", "detail"]
        .iter()
        .filter_map(|key| result.get(key).and_then(Value::as_str))
        .find_map(|word| CODES.iter().copied().find(|code| *code == word))
        .or_else(|| {
            REFUSALS.iter().find(|(says, _)| error.starts_with(says)).map(|(_, code)| *code)
        })
        .unwrap_or(OTHER)
}

impl Hub {
    /// Counts the end of a turn (`record_last_turn`, which every turn's end passes once).
    pub(in crate::hub) fn count_turn_end(&self, session: &Session, result: &Value) {
        let (created, device) = session.read_meta(|m| (m.created_at, m.remote_origin));
        let mut ends = self.cloud_report.turn_ends.lock().unwrap_or_else(|e| e.into_inner());
        ends.ended(&session.id, created, device, result);
    }

    /// Counts a start another device asked for that this machine refused (`session/new`).
    pub(crate) fn count_refused_start(&self, error: &RpcError) {
        let mut ends = self.cloud_report.turn_ends.lock().unwrap_or_else(|e| e.into_inner());
        ends.start_refused(error);
    }

    /// The activity report's `turn_ends` block; None for a build with no hash.
    pub(crate) fn turn_ends_block(&self) -> Option<Value> {
        let ends = self.cloud_report.turn_ends.lock().unwrap_or_else(|e| e.into_inner());
        ends.block(crate::build_info::build())
    }
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "turn_ends_tests.rs"]
mod tests;
