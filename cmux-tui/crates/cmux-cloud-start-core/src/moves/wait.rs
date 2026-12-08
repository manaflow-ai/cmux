//! The Cloud flows' waits and start rules: how long a start waits on a machine's link and how it
//! spaces its redials, what counts as the wait being done, which failure is a link dropping under
//! a start, how long a `cmux cloud start-session` run's end is kept, when a machine list still
//! answers, and the start's request and words. The app observes its main-actor state and asks
//! here what that state means; the observation itself stays the app's.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

/// The waits' deadlines, in milliseconds.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Deadlines {
    /// A start's redials: the first delay, growing to `start_redial_maximum_ms`, so a new
    /// machine's receiver that answers half a minute after its record runs is dialed again
    /// within seconds.
    pub start_redial_initial_ms: u64,
    pub start_redial_maximum_ms: u64,
    /// How long, after a machine update restarts its daemon, a start or a copy waits for the new
    /// link (its handshake key to change).
    pub relink_ms: u64,
    /// How long a machine's workspace read waits for this connection's first tree.
    pub workspace_tree_ms: u64,
    /// How long a `cmux cloud start-session` run's end is kept for the next same ask.
    pub run_kept_ms: u64,
    /// How many ended runs are kept at most.
    pub runs_kept: usize,
}

pub const DEADLINES: Deadlines = Deadlines {
    start_redial_initial_ms: 1_000,
    start_redial_maximum_ms: 10_000,
    relink_ms: 90_000,
    workspace_tree_ms: 10_000,
    run_kept_ms: 600_000,
    runs_kept: 32,
};

/// One look at a link a start waits on (the app's `CloudWait.linkFailure`).
#[derive(Clone, Copy, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct LinkLook {
    pub connected: bool,
    /// A failure shows now.
    pub failed: bool,
    /// No failure showed since the wait began, or it cleared: a failure showing now is this connect's.
    pub cleared: bool,
}

/// Whether the wait is done after `look`, and whether a failure has cleared since it began. A
/// failure already showing when the wait begins is the last link's: it ends the wait only once
/// the new connect cleared it and failed again, or at the deadline.
pub fn link_look(look: LinkLook) -> (bool, bool) {
    if look.connected {
        return (true, look.cleared);
    }
    if !look.failed {
        return (false, true);
    }
    (look.cleared, look.cleared)
}

/// How many times one start's link wait connects an ended link again. The wait's beats are 1 s
/// growing to 10 s over its 180 s, so this covers a daemon restart of a minute or more; a link
/// the server refuses every time (a revoke) costs at most this many refused connects.
pub const START_REDIALS: u32 = 12;

/// One beat of a start's link wait (the app's `CloudMachineSession.linkUp`).
#[derive(Clone, Copy, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RedialLook {
    /// The app link ended (its failure shows) and no connect runs.
    pub ended: bool,
    /// The machine's record reads running.
    pub running: bool,
    /// The machine's record reads paused.
    pub paused: bool,
    /// This wait resumed the machine already.
    pub resumed: bool,
    /// This wait's connects of an ended link so far.
    pub redials: u32,
}

/// What a start's link wait does on one beat.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Redial {
    Nothing,
    /// Resume the paused machine (once per wait: a start that settles back to paused is the
    /// platform's answer).
    Resume,
    /// Connect the ended link again.
    Connect,
}

/// What a start's link wait does on one beat. A running machine's link that ended is connected
/// again, up to [`START_REDIALS`] times: a new machine's updater restarts its services seconds
/// after the machine comes up, which ends the first connect's handshake ("daemon no longer has
/// the requested logical session"), and with no redial the start waited out its 180 s and said
/// the machine didn't connect (staging app-chat probe, 2026-11-08 14:36Z, run 42490252327). The
/// carrier cut (#37210) deleted the redial #32469 had added.
pub fn start_redial(look: RedialLook) -> Redial {
    if look.paused {
        return if look.resumed { Redial::Nothing } else { Redial::Resume };
    }
    if look.ended && look.running && look.redials < START_REDIALS {
        return Redial::Connect;
    }
    Redial::Nothing
}

/// How long a record a create's or a spare claim's own answer gave stays the machine's state for an
/// attach: the platform answered it moments ago, and its idle auto-pause parks a machine only after
/// minutes with no use, so it cannot have parked a machine it just answered as running.
pub const ANSWER_FRESH_MS: u64 = 10_000;

/// One look at a machine an attach is about to connect (the app's
/// `CloudMachineSession.refreshIfMaybePaused`).
#[derive(Clone, Copy, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RecordLook {
    /// Its daemon connection is up.
    pub connected: bool,
    /// The record reads paused (the attach resumes it, no read needed).
    pub paused: bool,
    /// The record reads running.
    pub running: bool,
    /// How long ago a create's or a spare claim's answer gave the record; none for a list's.
    pub answered_ago_ms: Option<u64>,
}

/// Whether an attach reads the machine's record again before it connects: a machine with no daemon
/// connection that does not read paused may be one the idle auto-pause parked behind the app's
/// copy. Not one a create's or claim's answer gave as running within [`ANSWER_FRESH_MS`]: that read
/// was the claimed spare's whole `connect.resume` (175 to 266 ms, 1.2 s at worst, in the production
/// chat probe's 31 good starts of 2026-11-21), with its link already up or dialing.
pub fn rereads_record(look: RecordLook) -> bool {
    if look.connected || look.paused {
        return false;
    }
    !(look.running && look.answered_ago_ms.is_some_and(|ago| ago < ANSWER_FRESH_MS))
}

/// Whether a machine's link came back after an update restarted its daemon: its handshake key is
/// there and differs from the one before (`refused`, a refused handshake, is no new link).
pub fn relinked(before: Option<&str>, now: Option<&str>, refused_counts: bool) -> bool {
    now.is_some_and(|now| Some(now) != before && (refused_counts || now != "refused"))
}

/// The Darwin errno of a socket file that is gone, and of a refused connect (the app's).
pub const ENOENT: i32 = 2;
pub const ECONNREFUSED: i32 = 61;

/// A start's failure, as the app's daemon client named it.
#[derive(Clone, Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum StartFailure {
    ConnectionClosed,
    ConnectFailed {
        code: i32,
    },
    /// A request with no reply in time; `what` is the app's `"<cmd> (no reply within …)"`.
    TimedOut {
        what: String,
    },
    /// The machine refused the start with a reason code (acpmux's `data.reason`, as the machine's
    /// daemon passed it on): `agent_session.refused` with `daemon.restarting` is its acpmux
    /// stopping under the start.
    Refused {
        #[serde(default)]
        reason: Option<String>,
    },
    Other,
}

/// acpmux's refusal of a request its stop cut or refused (`recovery.rs` `DAEMON_RESTARTING`).
pub const DAEMON_RESTARTING: &str = "daemon.restarting";

/// The requests a fresh connection sends before anything else: no reply to one of them means
/// the link carries nothing, not that the machine refused.
const FIRST_REQUESTS: [&str; 2] = ["identify", "set-client-info"];

/// Whether a start's failure is its link dropping under it, which a relink and one more try can
/// help: the connection closed (an EOF right after a resume), the link socket was gone or
/// refused while its carrier rebound it (start matrix run 42125025387), or a fresh connection's
/// first request got no reply: a link left from before the machine's daemon restarted takes
/// the bytes and answers nothing (NIGHTLY 743185fa3, 2026-11-10: "started but its agent didn't
/// (timed out: identify (no reply within 10.0 seconds))" on 4 of 4 starts). A timeout on any
/// later request, the start itself included, may have run on the machine and stays a failure.
/// The machine's acpmux restarting under the start (`daemon.restarting`, which acpmux marks
/// `retryable`: Cloud chat proof run 46167191461, "refused to start the agent chat
/// (agent_session.refused: daemon.restarting)") is the same drop one hop further: the start
/// is sent once more, to the acpmux that replaces it, as after an EOF.
pub fn link_dropped(failure: &StartFailure) -> bool {
    match failure {
        StartFailure::ConnectionClosed => true,
        StartFailure::ConnectFailed { code } => *code == ENOENT || *code == ECONNREFUSED,
        StartFailure::TimedOut { .. } => link_stale(failure),
        StartFailure::Refused { reason } => reason.as_deref() == Some(DAEMON_RESTARTING),
        StartFailure::Other => false,
    }
}

/// The pauses before each try again of a start the machine's acpmux refused as restarting, in
/// milliseconds: about 7.75 s in all, well inside [`Deadlines::relink_ms`].
pub const RESTART_PAUSES_MS: [u64; 5] = [250, 500, 1_000, 2_000, 4_000];

/// The pauses before each try again of a start its machine's acpmux refused as restarting
/// (`daemon.restarting`), growing: none for any other failure. The app keys a machine's acpmux
/// (remote approvals) by restarting it, and a start sent right after the keyed restart answered
/// went to the old acpmux while it stopped: Cloud chat proof run 46245954782 (prod, 2026-11-29),
/// whose second machine's start came 6 ms after "remote approvals on" and was refused
/// `daemon.restarting` twice in a row, the one more try sent at once, and the new machine was
/// deleted. The stop ends in seconds, so the start waits a growing pause before each try
/// instead of one try at once.
pub fn restart_pauses_ms(failure: &StartFailure) -> &'static [u64] {
    match failure {
        StartFailure::Refused { reason } if reason.as_deref() == Some(DAEMON_RESTARTING) => {
            &RESTART_PAUSES_MS
        }
        _ => &[],
    }
}

/// Whether a start's failure says the link the app holds is stale: a fresh connection's first
/// request got no reply, so the link takes the bytes and answers nothing (one left from before
/// the machine's daemon restarted). The app still holds that link as connected, so waiting for
/// "a link is up" answers at once with the same dead link and the one more try timed out again
/// (cosmic-gray 2026-11-27 21:xxZ, 2 AutoCloud starts: "started but its agent didn't (timed out:
/// identify (no progress for 10.0 s))"). Its relink drops that link and waits for a new one.
pub fn link_stale(failure: &StartFailure) -> bool {
    match failure {
        StartFailure::TimedOut { what } => {
            what.split_whitespace().next().is_some_and(|cmd| FIRST_REQUESTS.contains(&cmd))
        }
        _ => false,
    }
}

/// The CLIs' error code for a daemon too old for the verb.
pub const OUTDATED: &str = "machine_outdated";

/// Whether an answer is the machine's older daemon refusing it: `machine_outdated` about the
/// machine, never this Mac's own daemon (`side` `source`). A chat start's copy refused that way
/// updates the machine and copies once more, on its new link.
pub fn updates_before_copying_again(
    ok: bool,
    error_code: Option<&str>,
    side: Option<&str>,
) -> bool {
    !ok && error_code == Some(OUTDATED) && side != Some("source")
}

/// A kept run's end is handed to the next same ask while it is at most this old.
pub fn run_reusable(age_ms: u64) -> bool {
    age_ms <= DEADLINES.run_kept_ms
}

/// One ended run kept for the next same ask, by the app's id for it.
#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KeptRun {
    pub id: u64,
    pub age_ms: u64,
}

/// The kept runs to drop: the expired ones, then the oldest beyond `keeping`.
pub fn runs_to_drop(kept: &[KeptRun], keeping: usize) -> Vec<u64> {
    let (expired, mut live): (Vec<&KeptRun>, Vec<&KeptRun>) =
        kept.iter().partition(|run| run.age_ms >= DEADLINES.run_kept_ms);
    // Oldest first: the largest age.
    live.sort_by(|a, b| b.age_ms.cmp(&a.age_ms).then(a.id.cmp(&b.id)));
    let over = live.len().saturating_sub(keeping);
    expired.iter().chain(live.iter().take(over)).map(|run| run.id).collect()
}

/// Whether a loaded Cloud machine list still answers for `account`: loaded for it, less than
/// `within_ms` ago.
pub fn list_current(
    loaded_ago_ms: Option<u64>,
    loaded_for: Option<&[Option<String>]>,
    account: &[Option<String>],
    within_ms: u64,
) -> bool {
    loaded_ago_ms.is_some_and(|ago| ago < within_ms) && loaded_for == Some(account)
}

/// Whether a Cloud start that is not an agent chat's (a terminal's or a script's `cmux cloud
/// start-session`) starts as the person's Start would: their gesture, or any run while they let
/// agents start Cloud sessions without asking (`cloud.agentsStartWithoutAsking`), since an agent
/// in a terminal looks like the person there. Leo, 2026-11-04: "it had this prompt idk if we want that".
pub fn starts_as_person(by_person: bool, delegated: bool) -> bool {
    by_person || !crate::ask::agent_asks_first(delegated)
}

/// Every send copies through the content-addressed store (cmux-platform `/v1/sync`), Personal or
/// team, on every sign-in: the platform serves it in production and development (staging too), and
/// a team account uses the same per-person store. Where the store is off (404 `sync.not_found`) or
/// fails before the machine wrote a file, the copy goes over the link as before
/// (cmux-tui `link/sync_cli/store.rs`), so a start never fails because the store is down.
pub fn copies_through_store() -> bool {
    true
}

/// `text` as one shell word: as it is when it is a plain name, else in single quotes.
pub fn shell_quoted(text: &str) -> String {
    let plain = |c: char| c.is_ascii_alphanumeric() || "._-".contains(c);
    if !text.is_empty() && text.chars().all(plain) {
        return text.to_owned();
    }
    format!("'{}'", text.replace('\'', r"'\''"))
}

/// The facts of a `cloud.startChat` send's plan request (`cmux link start-chat plan --request`).
#[derive(Clone, Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct PlanFacts {
    pub key: String,
    pub account: Vec<Option<String>>,
    pub workspace: Option<String>,
    pub user: Option<String>,
    /// The machines the account's list named, as the pick reads them.
    pub machines: Vec<Value>,
    pub local: Option<String>,
    /// The store's others: kept for a pin, never picked.
    pub stored: Vec<String>,
    pub environment: Option<String>,
    /// The cmux access token goes on stdin.
    pub access: bool,
    pub reservation_key: Option<String>,
    pub platform: Option<String>,
    pub team: Option<String>,
    pub ensure_project: Option<bool>,
}

/// The plan's request: the send's key, account and Mac workspace, who is signed in, the machines,
/// the store's others, and the chat's folder, environment and token flag.
pub fn plan_request(facts: &PlanFacts) -> String {
    let mut request = Map::new();
    request.insert("key".into(), Value::String(facts.key.clone()));
    request.insert("account".into(), Value::String(crate::start::account_text(&facts.account)));
    request.insert("loaded".into(), Value::Bool(true));
    request.insert("machines".into(), Value::Array(facts.machines.clone()));
    request.insert("stored".into(), facts.stored.iter().cloned().map(Value::String).collect());
    request.insert("credential_on_stdin".into(), Value::Bool(facts.access));
    for (name, value) in [
        ("user", &facts.user),
        ("workspace", &facts.workspace),
        ("local", &facts.local),
        ("environment", &facts.environment),
        ("reservation_key", &facts.reservation_key),
        ("platform", &facts.platform),
        ("team", &facts.team),
    ] {
        if let Some(value) = value {
            request.insert(name.into(), Value::String(value.clone()));
        }
    }
    if let Some(ensure) = facts.ensure_project {
        request.insert("ensure_project".into(), Value::Bool(ensure));
    }
    Value::Object(request).to_string()
}

#[cfg(test)]
mod tests;
