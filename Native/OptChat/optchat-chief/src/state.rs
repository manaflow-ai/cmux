//! The host's durable state, its only writer being the host. Each entry is
//! a to-do whose effect an owner dedupes (the conversation owner by
//! idempotency key), so a lost write costs a replay, never a duplicate reply.
//!
//! Since 2026-10-06 it lives in the `state` table of the Chief home's memory
//! database (`$MUX_HOME/optchat/memory.sqlite3`), one row per top-level
//! field (`host/<field>`, its JSON value), next to the log it describes, so
//! the brain can move it in the same transaction as the messages it logs
//! (`OptChat::append_with`). The old `host.json` is read into the database
//! once (see `StateFile::attach`).

mod carry;
pub use carry::LegacyRelayCheck;

use std::collections::BTreeMap;
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use cmux_conversation::Op;
use optchat_host::{OptChat, StateWrite};
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// The prefix of the host state's keys in the `state` table.
pub const HOST_PREFIX: &str = "host/";
/// The prefix of the fold positions (`fold/<acpmux session id>`): the last
/// event seq of a turn session already in the log, written in the same
/// transaction as the entries folded from it.
pub const FOLD_PREFIX: &str = "fold/";

/// The state key of a session's fold position.
pub fn fold_key(session: &str) -> String {
    format!("{FOLD_PREFIX}{session}")
}

/// The write that records `after` as `session`'s fold position.
pub fn fold_write(session: &str, after: u64) -> StateWrite {
    (fold_key(session), Some(after.to_string()))
}

/// Only a cursor, never shell output. Keep this outside FOLD_PREFIX so
/// crash recovery cannot mistake it for another interrupted session.
pub(crate) fn terminal_key(session: &str) -> String {
    format!("fold-terminal/{session}")
}

/// A command may have started before any output or terminal ID arrived.
pub(crate) fn active_key(session: &str) -> String {
    format!("fold-active/{session}")
}

/// A live probe may see a command before the orphan reader can
/// commit its page. Never use this as a replay or completion cursor.
pub(crate) fn observed_work_key(session: &str) -> String {
    format!("observed-work/{session}")
}

pub(crate) fn uncommitted_work(chat: &OptChat, session: &str) -> bool {
    match chat.state(&observed_work_key(session)) {
        Ok(Some(seq)) => seq.parse::<u64>().is_ok_and(|n| n > folded(chat, session)),
        Ok(None) => false,
        Err(_) => true,
    }
}

pub(crate) fn completed_key(session: &str) -> String {
    format!("fold-completed/{session}")
}

pub(crate) fn reply_key(session: &str) -> String {
    format!("fold-reply/{session}")
}

/// Replay only the unfinished history note before a queued admission.
/// It must never be published as a draft for the foreground prompt.
pub(crate) fn between_key(session: &str) -> String {
    format!("fold-between/{session}")
}

pub(crate) fn draft_key(session: &str) -> String {
    format!("fold-draft/{session}")
}

pub(crate) fn partial_key(session: &str) -> String {
    format!("fold-partial/{session}")
}

pub(crate) fn moved_key(session: &str) -> String {
    format!("fold-moved/{session}")
}

pub(crate) fn background_key(session: &str) -> String {
    format!("fold-background/{session}")
}

/// Remember the original adapter across a crash without re-resolving a
/// profile that could have been changed by the time recovery runs.
pub(crate) fn pi_key(session: &str) -> String {
    format!("fold-pi/{session}")
}

/// Written with the final journal page, consumed with the owner's
/// failure message. A recovered tool must never be run again solely
/// because the worker died between those two transactions.
pub(crate) fn pi_failed_key(session: &str) -> String {
    format!("fold-pi-failure/{session}")
}

/// An observed profile awaiting admission. The session can vanish
/// between two slices of the same lookup, or the host can restart.
pub(crate) fn pending_profile_key(session: &str) -> String {
    format!("fold-pending-profile/{session}")
}

pub(crate) fn forget_fold(session: &str) -> [StateWrite; 14] {
    [
        (fold_key(session), None),
        (pi_key(session), None),
        (pi_failed_key(session), None),
        (pending_profile_key(session), None),
        (terminal_key(session), None),
        (active_key(session), None),
        (observed_work_key(session), None),
        (completed_key(session), None),
        (reply_key(session), None),
        (between_key(session), None),
        (partial_key(session), None),
        (draft_key(session), None),
        (moved_key(session), None),
        (background_key(session), None),
    ]
}

/// A moved session lives until conditional close. Leave any staged
/// output until then, including when the host is replaced.
pub(crate) fn hand_off_fold(session: &str) -> Vec<StateWrite> {
    let keep = [partial_key(session), draft_key(session), pi_key(session)];
    forget_fold(session)
        .into_iter()
        .filter(|(key, _)| !keep.contains(key))
        .collect()
}

/// How far `session`'s events are in the log (0: none recorded).
pub fn folded(chat: &OptChat, session: &str) -> u64 {
    chat.state(&fold_key(session))
        .ok()
        .flatten()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0)
}

/// A process can start on a kept session before Chief gets the next
/// prompt. Its completion may come after that prompt has finished.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct EarlierWork {
    #[serde(default)]
    pub prompt: String,
    pub admitted_at: u64,
    /// Last event before a different caller took the predecessor's
    /// place. A report in that gap needs an independently known cause.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub predecessor_through: Option<u64>,
    /// Old reports can be committed before admission while the
    /// process reader still has to replay their start records.
    #[serde(default)]
    pub delivered_through: u64,
    pub tools: std::collections::BTreeSet<String>,
    pub answers: Vec<String>,
}

/// The original message ids this session answered. A later report can
/// reply to exactly those messages. Never consult the current turn.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReportRecipient {
    pub answers: Vec<String>,
    /// (background start, text fingerprint) recorded with the outbox.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub posted: Option<(u64, u64)>,
}

/// [`HostState::kept_turn`]: the brain's kept turn (`brain::turns::KeptTurn`) on disk.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct KeptTurnState {
    #[serde(default)]
    pub report_route: ReportRecipient,
    /// The acpmux session id; the same as [`HostState::kept_session`].
    pub session: String,
    /// The last event seq the kept turn folded.
    pub after: u64,
    /// Report starts suppressed by the stop tool, until their ends are folded.
    #[serde(default, skip_serializing_if = "std::collections::BTreeSet::is_empty")]
    pub stopped: std::collections::BTreeSet<u64>,
    /// A permission may still precede that transcript cursor.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asks_after: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cost_total: Option<u64>,
    /// The session's shape (`keep_sig`).
    pub sig: u64,
    /// The frozen view's parts at the kept turn's end: (level, index, built).
    #[serde(default)]
    pub view_identity: Vec<(u32, u64, bool)>,
    /// The log length the session has read.
    pub seen_end: u64,
    pub tokens: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conversation: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct HostState {
    /// Saved by hosts that verified the origin of every new Home turn.
    /// Older saves need a one-time check of unlabelled cut requests.
    #[serde(default)]
    pub inbox_origins_migrated: bool,
    /// A live turn started with unverified sender rights before upgrade.
    /// Retire just that session before retrying with restricted rights.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unverified_inbox_session: Option<String>,
    /// Interrupted replacements launched by a host which lost the
    /// carried relay's policy. Keep the exact IDs until adoption finishes.
    #[serde(default, skip_serializing_if = "std::collections::BTreeSet::is_empty")]
    pub unverified_relay_sessions: std::collections::BTreeSet<String>,
    /// Candidate from a pre-route handoff and the logged Home messages
    /// that can identify its opening. Resolve only once acpmux reconnects.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub legacy_relay_check: Option<LegacyRelayCheck>,
    /// An ambiguous pre-upgrade cut may be an owner's own paste. Hold
    /// the original rows until Home verifies their immutable sender keys.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub inbox_owner_check: Vec<(u64, String)>,
    /// The Chief conversation (from conversation-create).
    #[serde(default)]
    pub conversation: Option<String>,
    /// Highest conversation seq whose waking message is in the OptChat log
    /// (or which needed none). The read cursor follows it, so a message is
    /// logged once even across restarts.
    #[serde(default)]
    pub logged_seq: u64,
    /// Acknowledged messages after a gap. Keep their ids until the
    /// contiguous read cursor catches up, including across a restart.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub logged_ahead: BTreeMap<u64, String>,
    /// Conversation ops not yet confirmed by the owner, in order.
    #[serde(default)]
    pub outbox: Vec<OutboxEntry>,
    /// The turn whose messages are logged but whose reply is not posted yet.
    #[serde(default)]
    pub turn: Option<PendingTurn>,
    /// The turn session kept for the next turn (`Settings::keep_turn_session`):
    /// a host that restarts with no [`HostState::kept_turn`] for it ends it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kept_session: Option<String>,
    /// What the kept session has read and its shape, so a host that restarts (an app
    /// update's handoff, every half hour or so on NIGHTLY) prompts the same session
    /// again instead of starting a new one: a `session/new` per update cost a whole
    /// uncached view and, on a saturated host, the Chief's reply (Leo, 2026-12-09).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kept_turn: Option<KeptTurnState>,
    /// E22: what the last turn answered (message ids): a spawn made after
    /// that turn's end still belongs to it.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub last_answers: Vec<String>,
    /// The (conversation, run) of those answers, for reports of a late spawn.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_run: Option<(String, String)>,
    /// E22: what a turn stopped for a newer message answered: the next turn
    /// answers it too.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub carry_answers: Vec<String>,
    /// A replacement turn inherits the strictest policy of the
    /// requests it explicitly continues, even across a restart.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub carry_requires_approval: bool,
    /// IDs behind the aggregate bit above. A legacy save can have the
    /// bit alone, in which case its full set must still ask.
    #[serde(default, skip_serializing_if = "std::collections::BTreeSet::is_empty")]
    pub carry_approval_ids: std::collections::BTreeSet<String>,
    /// Origin of each carried answer. Older Home corrections can be
    /// waiting when another conversation receives its saved reports.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub carry_conversations: BTreeMap<String, String>,
    /// The Chief conversation's person messages that no posted reply has
    /// answered yet (brain/reply_ledger.rs, user 2026-10-21: "the Chief never
    /// forgets to respond"). Kept across restarts; a message leaves only when
    /// a reply posts, the owner stops its turn, or the failure note posts.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub awaiting: Vec<Awaiting>,
    /// Messages closed by the most recent owner Stop, until another message
    /// or turn. Explicit Continue alone reopens them.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stopped_reply: Option<StoppedReply>,
    /// Consecutive pre-tool routing failures on scheduled runs in this Home.
    /// Committed with the first notice so a restart cannot flood the chat.
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub automation_routing_failures: u64,
    /// The outcome ledger (brain/outcome_ledger.rs): finished subagents whose
    /// outcome no Chief post has told the person yet.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub untold: Vec<Untold>,
    /// The loop guard refuses the Chief's messages in its conversation
    /// (`agent_budget`, brain/budget_hold.rs): set by a refusal, cleared by
    /// the person's next message or a Chief message the owner takes. While
    /// set, `stop`/`sleep` are not refused for untold work and the
    /// `[untold]`/`[no text]` notes wait for the person's next turn.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub budget_hold: bool,
    /// Subagents a turn started with no words while the guard held: the
    /// person's next turn names them (brain/budget_hold.rs).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub held_spawns: Vec<String>,
    /// E22: ids a posted reply named in `answers_pending`: the turn that
    /// ends their work answers them even when it says nothing (a done
    /// marker), so a waiting `cmux chief -p` ends.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub open_answers: Vec<String>,
    /// Delivered agent messages waiting for an exact ACP completion.
    /// A silent reply ends the wait without satisfying a person's watchdog.
    /// Map the message ID to its chat. A child can mention a side-chat
    /// assignment when reporting back in Home after a restart.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub relay_waiters: BTreeMap<String, String>,
    /// The report's own address, captured before its receipt is consumed.
    /// A child can have another assignment by the time a reply names the line.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub report_routes: BTreeMap<u64, ReportRoute>,
    /// Child sessions (acpmux session id) the Chief started.
    #[serde(default)]
    pub children: BTreeMap<String, ChildRecord>,
    /// Turn sessions whose connection was lost mid-turn: folded and removed
    /// at the next acpmux connect.
    #[serde(default)]
    pub orphans: Vec<crate::turn::Orphan>,
    /// Sessions with outstanding moved jobs. A clean host handoff
    /// must not turn them into reaping candidates on the next Up.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub moved_reports: BTreeMap<String, crate::brain::MovedReports>,
    /// The original destination when the move is first discovered
    /// during adoption, after an interrupted foreground turn.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub orphan_conversations: BTreeMap<String, String>,
    /// Kept sessions submitted to acpmux but not yet seen starting
    /// this prompt. A Stop can withdraw only this id until the journal
    /// after the saved cursor shows our turn in control.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub pending_reuse: BTreeMap<String, (String, u64)>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub earlier_work: BTreeMap<String, EarlierWork>,
    /// Main reply obligations carried by a specific adopted turn.
    /// Stop must never dismiss messages queued after that turn.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub orphan_replies: BTreeMap<String, AdoptedReply>,
    /// Section 9: each `spawn` call and its subagents, by spawn id.
    #[serde(default)]
    pub spawns: BTreeMap<String, SpawnRecord>,
    /// `control cap N`: the live cap set at run time (0: no cap); None: the
    /// env's (`OPTCHAT_MAX_LIVE_SUBAGENTS`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_cap: Option<usize>,
    /// `control cloud PEER|off`: the acpmux peer subagents run on by
    /// default, set at run time (empty: off, local); None: the env's
    /// (`OPTCHAT_SUBAGENT_PEER`). plans/cmux-next/cloud-subagents-DESIGN.md.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cloud_peer: Option<String>,
    /// The number of the next subagent id (`a<N>`), unique for this home.
    #[serde(default)]
    pub next_subagent: u64,
    /// The engine the last turn ran on (`TurnEngine::describe`): a change
    /// is logged as a note.
    #[serde(default)]
    pub engine: Option<String>,
    /// Logged turn images whose description note is not written yet: the
    /// next connect reads them from the owner again and describes them.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub undescribed: Vec<crate::brain::images::ImageRef>,
    /// Turns a host stop cut after their human messages were logged: each
    /// runs again as one resume turn (E23, the reference client's `resume`),
    /// cleared when its note is logged.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub resumes: Vec<Resume>,
    /// Completed report projections whose owner append was interrupted.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub pending_reports: Vec<PendingReport>,
    /// The view up to and including the last turn's marked block, by size
    /// and hash (`optchat_core::mark_piece`): saved with that turn's
    /// messages, so the first turn after a restart still marks within the
    /// API's lookback of it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_mark: Option<MarkRecord>,
    /// The frozen view of spec 5a and where its delta starts: the turns'
    /// input repeats it byte for byte until a re-render (optchat_core::turn_input).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frozen: Option<FrozenRecord>,
    /// G9: the floor of each side conversation (not the main one) the
    /// chief's wake queue woke, by conversation id.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub side: BTreeMap<String, SideFloor>,
    /// The compactor's failure notice now in the conversation (cx-1hpt):
    /// a host start whose probe fails again posts none, and a good probe
    /// retracts it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compactor_notice: Option<PostedNotice>,
    /// The thread root of each user message of the Chief conversation that
    /// is itself a thread reply, by message id (a top-level message is its
    /// own root and has no entry): a reply to it, even a subagent's report
    /// after a restart, goes into that thread. Keep recent roots plus
    /// any still referenced by active work, just as in side chats.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub message_roots: Vec<(String, String)>,
    /// (conversation, parent, root) for recent side threads. A group
    /// reply to a top-level message uses that same message as its root.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub side_threads: Vec<(String, String, String)>,
    /// Wakes the Chief asked for with `sleep` (brain/wakes.rs), soonest
    /// first. At most [`WAKES_KEPT`].
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub wakes: Vec<Wake>,
    /// The automations the person asked for (automations.rs), oldest
    /// first. At most [`crate::automations::AUTOMATIONS_MAX`].
    #[serde(
        default,
        skip_serializing_if = "Vec::is_empty",
        deserialize_with = "crate::automations::deserialize_kept"
    )]
    pub automations: Vec<crate::automations::Automation>,
    /// The number of the next automation id (`au<N>`), unique for this home.
    #[serde(default)]
    pub next_automation: u64,
    /// Watches the Chief started with `watch` (brain/watches.rs), oldest
    /// first. At most `WATCHES_KEPT`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub watches: Vec<Watch>,
    /// The number of the last watch started (`w<N>`); ids never repeat.
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub last_watch: u64,
    /// The cloud peers whose VMs this Chief paused (B4,
    /// cloud-subagents-DESIGN.md). Saved, so a Chief that restarts or moves to
    /// another Mac resumes such a VM before it tells a subagent there.
    #[serde(default, skip_serializing_if = "std::collections::BTreeSet::is_empty")]
    pub cloud_paused: std::collections::BTreeSet<String>,
}

/// How many completed subagent spawn records stay in the live host state.
/// Their reports remain in the conversation log; this is only the routing and
/// workspace metadata needed for recent replies and `agents`.
pub const SPAWNS_KEPT: usize = 256;

/// One watch the Chief started with `watch`: the host runs `command` off
/// the turn until a line of its output matches `until` (or, without
/// `until`, it exits), or `deadline_ms` passes, then a note wakes the Chief.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Watch {
    /// `w<N>`.
    pub id: String,
    /// The shell command (`sh -c`).
    pub command: String,
    /// A regex on its output lines; None: fire when the command exits.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub until: Option<String>,
    /// The Chief's own words, shown in the note.
    #[serde(default)]
    pub note: String,
    /// When the Chief started it (ms since the epoch).
    pub asked_ms: u64,
    /// When it fires as timed out (ms since the epoch).
    pub deadline_ms: u64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct PendingReport {
    pub conversation: String,
    pub run: Value,
    pub steps: Vec<Value>,
}

/// How many pending wakes `HostState::wakes` keeps.
pub const WAKES_KEPT: usize = 8;

/// One wake the Chief asked for with `sleep`: at `at_ms` (wall clock, ms
/// since the epoch) a note with `note` starts a turn.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Wake {
    /// When it is due (ms since the epoch).
    pub at_ms: u64,
    /// When the Chief asked for it (ms since the epoch).
    pub asked_ms: u64,
    /// Why: the Chief's own words, shown in the wake note.
    #[serde(default)]
    pub note: String,
    /// `until: event`: a turn for a user message or a report that starts
    /// first drops this wake.
    #[serde(default)]
    pub until_event: bool,
    /// A `follow_up` (check_in.rs): its id (`fu_...`); None for a sleep wake.
    #[serde(default)]
    pub id: Option<String>,
    /// The loops/<task>.md the follow-up belongs to.
    #[serde(default)]
    pub loop_path: Option<String>,
    /// The person asked for this exact time: quiet hours never move it.
    #[serde(default)]
    pub for_person: bool,
}

/// How many thread roots `HostState::message_roots` keeps.
pub const MESSAGE_ROOTS_KEPT: usize = 512;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReportRoute {
    pub conversation: String,
    pub message: Option<String>,
    pub root: Option<String>,
}

impl HostState {
    /// The old harness may already be gone while a tool accepted by
    /// that turn still waits for its launch policy. Keep its floor
    /// until Home proves the sender or the new turn takes over.
    pub(crate) fn restricted_recovery(&self) -> bool {
        self.unverified_inbox_session.is_some()
            || !self.unverified_relay_sessions.is_empty()
            || !self.inbox_owner_check.is_empty()
            || self.resumes.iter().any(|r| r.requires_approval)
            // Stop removes the resume. A surviving session may still
            // have a tool in flight, even after a host restart. Older
            // journals don't say who started it. Require approval until
            // the old session is retired.
            || self.has_stopped_orphan()
    }

    pub(crate) fn has_stopped_orphan(&self) -> bool {
        self.orphans.iter().any(|o| o.owner_stopped)
    }

    pub(crate) fn set_logged_seq(&mut self, seq: u64) {
        self.logged_seq = seq;
        self.logged_ahead.retain(|at, _| *at > seq);
    }

    /// Protect the whole live batch, including reports delivered while
    /// the agent is answering. A resume quotes lines from a previous
    /// turn, so keep the chat's routes until that resume finishes.
    pub(crate) fn prune_report_routes(&mut self) {
        let mut older = self.report_routes.len().saturating_sub(MESSAGE_ROOTS_KEPT);
        if older == 0 {
            return;
        }
        let main = self.conversation.as_deref();
        let turn = self.turn.as_ref();
        let resumed = turn.is_some_and(|t| {
            t.items
                .iter()
                .chain(t.mid.iter().flat_map(|b| &b.items))
                .any(|i| i.resume)
        });
        self.report_routes.retain(|line, route| {
            if older == 0 {
                return true;
            }
            older -= 1;
            let chat = Some(route.conversation.as_str());
            turn.is_some_and(|t| {
                t.conversation.as_deref().or(main) == chat
                    && (resumed
                        || t.first_id.is_none_or(|first| *line >= first)
                        // A refused correction transfers carry_answers into
                        // the replacement in this very transaction.
                        || route.message.as_ref().is_some_and(|id| t.answers.contains(id)))
            }) || self
                .resumes
                .iter()
                .any(|r| r.conversation.as_deref().or(main) == chat)
                || route
                    .message
                    .as_ref()
                    .is_some_and(|id| self.carry_answers.contains(id))
        });
    }

    /// The recent-history limit must not orphan live work. A busy
    /// conversation can otherwise displace a thread just before a
    /// report is addressed, including across a restart.
    pub(crate) fn record_thread(
        &mut self,
        chat: Option<&str>,
        parent: &str,
        root: &str,
        mut queued: std::collections::HashSet<String>,
    ) {
        let extra = if let Some(chat) = chat {
            self.side_threads
                .retain(|(c, p, _)| c != chat || p != parent);
            self.side_threads
                .push((chat.to_owned(), parent.to_owned(), root.to_owned()));
            self.side_threads.len()
        } else {
            if parent == root || self.message_roots.iter().any(|(m, _)| m == parent) {
                return;
            }
            self.message_roots
                .push((parent.to_owned(), root.to_owned()));
            self.message_roots.len()
        }
        .saturating_sub(MESSAGE_ROOTS_KEPT);
        if extra == 0 {
            return;
        }
        // A late spawn still inherits the last completed assignment.
        queued.extend(self.last_answers.iter().cloned());
        queued.extend(self.open_answers.iter().cloned());
        queued.extend(self.relay_waiters.keys().cloned());
        queued.extend(self.carry_answers.iter().cloned());
        queued.extend(self.awaiting.iter().map(|a| a.id.clone()));
        queued.extend(self.turn.iter().flat_map(|t| t.answers.iter().cloned()));
        queued.extend(self.resumes.iter().flat_map(|r| r.answers.iter().cloned()));
        let mut old = extra;
        let mut keep = |id: &str| {
            if old == 0 {
                return true;
            }
            old -= 1;
            queued.contains(id) || self.spawns.values().any(|s| s.working_for(id))
        };
        if chat.is_some() {
            self.side_threads.retain(|(_, id, _)| keep(id));
        } else {
            self.message_roots.retain(|(id, _)| keep(id));
        }
    }

    pub fn note_root(&mut self, id: &str, root: &str) {
        self.record_thread(None, id, root, Default::default());
    }

    pub fn note_side_thread(&mut self, chat: &str, parent: &str, root: &str) {
        self.record_thread(Some(chat), parent, root, Default::default());
    }

    pub fn side_root(&self, chat: &str, parent: &str) -> Option<&str> {
        self.side_threads
            .iter()
            .rev()
            .find(|(c, p, _)| c == chat && p == parent)
            .map(|(_, _, root)| root.as_str())
    }

    /// The thread root of user message `id`: its recorded root, else itself.
    pub fn root_of(&self, id: &str) -> String {
        self.message_roots
            .iter()
            .find(|(m, _)| m == id)
            .map(|(_, r)| r.clone())
            .unwrap_or_else(|| id.to_owned())
    }
}

/// A notice the host posted and may take back.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PostedNotice {
    /// Its idempotency key and client_msg_id.
    pub key: String,
    /// Its message id, once the owner confirmed it (what a retract names).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message_id: Option<String>,
}

/// A side conversation's floor is dropped after this many days without a
/// wake (its conversation is quiet or gone; a later wake starts a new floor
/// at that wake).
pub const FLOOR_RETENTION_DAYS: u64 = 30;

/// How many handled message ids a side floor keeps (crash dedupe by id).
pub const FLOOR_IDS: usize = 64;

/// A side conversation's saved floor: every message at or below `seq` (or
/// with an id in `ids`) is in the OptChat log or needed none, so a wake
/// repeated after a crash never logs or answers it twice. It moves in the
/// same transaction as the messages it covers.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SideFloor {
    /// Highest seq handled.
    pub seq: u64,
    /// Like HostState::logged_ahead. A gap can outlive the recent ids list.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub logged_ahead: BTreeMap<u64, String>,
    /// The ids of the last handled messages, newest last (at most `FLOOR_IDS`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ids: Vec<String>,
    /// When the last wake for this conversation arrived (ms since the epoch).
    #[serde(default)]
    pub touched_ms: u64,
}

impl SideFloor {
    /// Records a handled message.
    pub fn handled(&mut self, seq: u64, id: &str) {
        self.seq = self.seq.max(seq);
        self.logged_ahead.retain(|at, _| *at > self.seq);
        if !id.is_empty() && !self.ids.iter().any(|i| i == id) {
            self.ids.push(id.to_owned());
            let extra = self.ids.len().saturating_sub(FLOOR_IDS);
            self.ids.drain(..extra);
        }
    }
}

/// One `spawn(tasks)` call (section 9): each subagent reports as it finishes.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpawnRecord {
    pub subs: Vec<SubRecord>,
    /// A report of this spawn is in the log.
    #[serde(default)]
    pub delivered: bool,
    /// When the spawn was made (ms since the epoch).
    #[serde(default)]
    pub started_ms: u64,
    /// The turn that spawned it (its reply key), for the trace.
    #[serde(default)]
    pub turn: Option<String>,
    /// A turn an automation's note started made it: its subagents never
    /// fire an `agent_done` automation (automations.rs).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub by_automation: bool,
    /// The originating conversation; reports must not follow the Chief into another chat.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conversation: Option<String>,
    /// E22: the messages that turn answered; each turn its reports cause
    /// answers them too, and says while a subagent of it still works.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub answers: Vec<String>,
}

/// A completed result still in the queue or awaiting a steer receipt
/// when the child began another assignment. Removed atomically on log.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnreadResult {
    pub text: String,
    pub conversation: Option<String>,
    pub answers: Vec<String>,
    pub requires_approval: bool,
}

impl SubRecord {
    pub(crate) fn report_floor(&self) -> u64 {
        self.report_floor
            .unwrap_or_else(|| self.floor.max(self.next_receipt))
    }

    pub(crate) fn replace_report(&mut self, report: Option<String>) {
        if self.report.is_some() {
            self.next_receipt = self.report_floor().saturating_add(1);
        }
        self.report = report;
        self.report_floor = None;
    }

    /// The next command can be assigned before the previous answer was
    /// logged. Retain the complete unconsumed result as one unit. A quiet
    /// update belongs to continuing work, so its final result replaces it.
    pub(crate) fn preserve_result(&mut self) {
        if self.stopped || self.waiting_ms != 0 || self.report.is_none() {
            return;
        }
        let receipt = self.report_floor();
        let conversation = self.report_run.take().map(|(chat, _)| chat);
        let previous = UnreadResult {
            text: self.report.take().expect("checked above"),
            answers: if conversation.is_some() {
                self.answers.clone()
            } else {
                Vec::new()
            },
            conversation,
            requires_approval: self.policy.as_deref() == Some(crate::approval::ASK),
        };
        self.previous_results.insert(receipt, previous);
        self.next_receipt = receipt.saturating_add(1);
        self.report_floor = None;
    }

    /// Starting or running and not cancelled: a cancelled one whose session
    /// never ends its turn is not at work (#7).
    pub fn at_work(&self) -> bool {
        matches!(self.status, SubStatus::Starting | SubStatus::Running) && !self.cancelled
    }

    /// Its task goes on: it runs, or has a report that starts a turn, or it
    /// waits on its own background work.
    fn still_works(&self) -> bool {
        self.continuing()
            || (self.status != SubStatus::Reported
                && !(self.status == SubStatus::Done && self.stopped))
    }

    /// Its last run ended only to wait on its own background work: its task
    /// goes on (the Chief's "at work" line names it) and its quiet report is
    /// no outcome. It holds no live slot while it waits.
    pub fn waiting(&self) -> bool {
        self.waiting_ms > 0
            && matches!(self.status, SubStatus::Done | SubStatus::Reported)
            && !self.cancelled
    }
}

impl SpawnRecord {
    /// A subagent still works or has a report waiting that starts a turn.
    pub fn working(&self) -> bool {
        self.subs
            .iter()
            .any(|s| s.still_works() || (!s.cancelled && !s.inbox.is_empty()))
    }

    /// Assignment answers stay available for replying to the old report.
    /// A standalone run has no new assignment, even when its session
    /// resumed before Chief saw the previous result. A tell binds anew.
    pub(crate) fn assigned(&self, sub: &SubRecord) -> bool {
        sub.report_run.is_some()
            || (sub.previous_results.is_empty() && (!self.delivered || self.conversation.is_none()))
    }

    /// A subagent still works for user message `id`: its own `answers` (a
    /// tell) name it, or it has none and the spawn's do.
    pub fn working_for(&self, id: &str) -> bool {
        self.subs.iter().any(|s| {
            let for_it = if s.answers.is_empty() {
                self.answers.iter().any(|a| a == id)
            } else {
                s.answers.iter().any(|a| a == id)
            };
            // A pending tell is independent of the result in flight.
            // A legacy inbox without a route still belongs to its
            // recorded assignment until the next delivery.
            let legacy = !s.cancelled
                && !s.inbox.is_empty()
                && s.report_run.is_some()
                && s.inbox.iter().all(|m| m.assignment.is_none());
            (for_it && self.assigned(s) && (s.still_works() || legacy))
                || (!s.cancelled
                    && s.inbox
                        .iter()
                        .filter_map(|m| m.assignment.as_ref())
                        .any(|a| a.answers.iter().any(|v| v == id)))
                || s.previous_results
                    .values()
                    .any(|result| result.answers.iter().any(|a| a == id))
        })
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SubStatus {
    /// Its session is being created.
    #[default]
    Starting,
    /// It waits for a free slot (`OPTCHAT_MAX_LIVE_SUBAGENTS` run at once;
    /// no cap by default).
    Queued,
    /// A turn runs, or one ended and was not read yet.
    Running,
    /// It ended a turn; `report` holds its last reply, not logged yet.
    Done,
    /// Its last report is in the log.
    Reported,
}

/// What opens a subagent's workspace later (`control show`): the key it
/// opens under, its sidebar group and its terminal's folder on this machine.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceSlot {
    /// The key it opens under: at first the one its session carries as
    /// CMUX_WORKSPACE_ID; a fresh one after `control hide` closed it (the
    /// daemon replays a mutation id it has seen, so a closed key never
    /// opens again).
    pub key: String,
    pub group: String,
    pub cwd: std::path::PathBuf,
}

/// A subagent's first prompt, kept until its session shows it, so a send
/// acpmux never took goes again.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Brief {
    /// The prompt's blocks: the view and the task, as first sent.
    pub blocks: Vec<Value>,
    /// The prompt id of its latest send.
    pub prompt_id: String,
    /// When it was last sent (ms since the epoch, the brain's clock).
    #[serde(default)]
    pub sent_ms: u64,
    /// How many times it was sent.
    #[serde(default)]
    pub sends: u32,
}

/// Completion notices received since the last autonomous turn started.
/// They can cross the end of an earlier turn, even across a restart.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskGroup {
    pub tasks: Option<bool>,
    pub exits: Option<bool>,
}

/// One subagent.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SubRecord {
    /// `a<N>`: what the Chief calls it (`tell`, `[id] report`).
    pub id: String,
    /// Its acpmux session, once created.
    #[serde(default)]
    pub session_id: Option<String>,
    /// The harness its session runs on (`subagent.start`'s), kept so its
    /// spend is still attributed after a host restart (usage.rs).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub harness: Option<String>,
    /// Its cmux workspace, once created.
    #[serde(default)]
    pub workspace: Option<String>,
    /// Where `control show` opens its workspace while it has none (hidden,
    /// as the Chief chose, sidebar_choice.rs, or closed by `control hide`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_slot: Option<WorkspaceSlot>,
    /// That workspace's public id (`ws_…`), when its place can name it: its
    /// report's work is shown there (show.rs `block_in`).
    #[serde(
        default,
        alias = "workspace_id",
        skip_serializing_if = "Option::is_none"
    )]
    pub ws_id: Option<String>,
    /// The acpmux peer (a cloud VM) it runs on; None: this machine. Only
    /// local subagents count against the live cap.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer: Option<String>,
    /// The acpmux daemon (its socket) its session was made on
    /// (`AgentPort::daemon`): a host that later runs on another daemon of the
    /// same Chief home does not find it there, and must not call it gone.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub daemon: Option<String>,
    /// Its own sandbox key's public id (`vmk_...`, agent_keys.rs) until it is
    /// revoked; the key itself is never stored here.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_key: Option<String>,
    /// Its own VM (`peer` chief-sub-<id>) was deleted after it finished and
    /// its work was pushed: a tell can no longer reach it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub vm_deleted: bool,
    /// When its own VM was last seen with this subagent not live (ms since
    /// the epoch); the VM is deleted `cloud.deleteAfterPausedDays` after
    /// it. Saved, so a host restart does not start the wait again.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vm_idle_since: Option<u64>,
    /// The fleet jobs its last report waits on (`fleet-wait: JOB` lines,
    /// fleet_wait.rs): its VM stays paused until one ends.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub fleet_wait: Vec<String>,
    pub status: SubStatus,
    /// The report waiting for the log.
    #[serde(default)]
    pub report: Option<String>,
    /// An empty follow-up can advance the session cursor before the
    /// earlier report is read. Its receipt still names the old cursor.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub report_floor: Option<u64>,
    /// The receipt is normally the session cursor. Two results at the
    /// same cursor (such as a failed launch) still need different IDs.
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub next_receipt: u64,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub previous_results: BTreeMap<u64, UnreadResult>,
    /// A real result can arrive while a continuation is queued. Its
    /// progress receipt may already have been read when the follow-up
    /// ends without a result of its own.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub continuation_result: Option<String>,
    /// The waiting report is of a run the user stopped: it starts no turn.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub stopped: bool,
    /// The session's event seq at its last read turn end.
    #[serde(default)]
    pub floor: u64,
    /// When its current run began (ms since the epoch), for the trace.
    #[serde(default)]
    pub run_ms: u64,
    /// The task's first characters (the workspace title).
    #[serde(default)]
    pub title: String,
    /// `ask` when it was spawned under the spawn floor (a turn another
    /// person started, or a live ask child): the host refuses its local
    /// effects.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub policy: Option<String>,
    /// A queued subagent's launch, saved so a restarted host still starts it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub queued_launch: Option<QueuedLaunch>,
    /// Automatic continues in a row after error stops (auto_resume.rs);
    /// 0 again after a run that ends with a real report.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub resume_attempts: u32,
    /// Landing and proof follow-ups the host sent it (sub_watch `unlanded`,
    /// a676; `unproven`): a report that says its work is not landed, or says
    /// it is done without its range and proof, gets one before the Chief
    /// hears of it.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub land_followups: u32,
    /// The harness it moves to (its account hit a usage limit) once the
    /// brain takes the move; saved, so a restart still moves it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub moving: Option<String>,
    /// It was moved off a harness whose account hit a usage limit, and has
    /// not ended a run with a real report since: it is not moved again.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub moved: bool,
    /// The acpmux machine a Chief move handed it to (`acpmux session move`,
    /// migrate_subagents.rs); None: where the Chief's own daemon runs. Its
    /// `session_id` stays the same across the move.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub place: Option<String>,
    /// Raised by every Chief move that changes its `place` (one write with it),
    /// so Home re-attaches an open tab where the session went
    /// (home-agent-pills-DESIGN.md, "Identity").
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub epoch: u64,
    /// Messages the Chief sent it that it has not got yet (queued or
    /// starting, or held while paused), oldest first. Saved, so a restart
    /// never drops one.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub inbox: Vec<InboxMessage>,
    /// Keys of the tells already taken (newest last, at most
    /// [`TELL_KEYS_KEPT`]): a repeat with one of them is not sent again.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub tell_keys: Vec<String>,
    /// The prompt to send the moment the interrupted turn stops
    /// (`control interrupt|restart` with a message).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub after_stop: Option<String>,
    /// `control pause`: no auto-resume, the inbox is held until `resume`.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub paused: bool,
    /// `control cancel`: it is over; nothing starts or resumes it.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub cancelled: bool,
    /// `control priority`: a queued one with a higher value starts first.
    #[serde(default, skip_serializing_if = "is_zero_i64")]
    pub priority: i64,
    /// Its pending permission request.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permission: Option<PendingPermission>,
    /// The user messages the turn that last told it answered (`tell` during
    /// a turn): its report answers them, and goes into their thread. This is
    /// retained after Home projection consumes the report so reply/send on
    /// the report line still targets the assignment's thread.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub answers: Vec<String>,
    /// The (conversation, run) assigning the current work, captured at spawn or tell.
    /// Cleared when its report is consumed. None means no known Home projection route.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub report_run: Option<(String, String)>,
    /// When its session last changed (ms since the epoch): stuck detection.
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub active_ms: u64,
    /// The stuck note of this run was sent.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub stuck_noted: bool,
    /// Who made it, its lifetime and its expiry (action_lifetime.rs): what the one reaper
    /// reads. None on a record from before lifetimes, which the reaper leaves alone.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub made: Option<crate::action_lifetime::Made>,
    /// Its task as spawned (the start, for `control status`).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub task: String,
    /// Automatic continues of a silent run (sub_watch.rs) in this run.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub auto_continues: u32,
    /// When the last automatic continue was sent (ms since the epoch).
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub continued_ms: u64,
    /// Its session exists but its first prompt (view and task) is not sent
    /// yet: tells wait in the inbox so they never arrive before the task.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub awaiting_task: bool,
    /// Its first prompt (view and task) until its session shows it
    /// (`Brain::confirm_brief`): sending it is not delivering it (12-13: a
    /// prompt sent while acpmux was swamped never reached the session, its
    /// lost answer was dropped, and the idle check settled two subagents that
    /// never had their task).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub brief: Option<Brief>,
    /// Idle with its goal still going on (Codex runs its next turns itself,
    /// goal.rs): the tick reads it again until it reports.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub goal_held: bool,
    /// It works under the goal (goal.rs): its session's stop condition lets
    /// it end a turn only when its task is done.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub goal: bool,
    /// This run began on its own after its last run ended (its session went
    /// busy with no tell or spawn from the Chief: an acpmux notice, or the
    /// person in its chat). Cleared when the run ends.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub reopened: bool,
    /// This run's session closed under it and the host sent the prompt that
    /// resumes it (`resume_closed`): a second close ends the run.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub closed_resumed: bool,
    /// When its last run ended only to wait on its own background work (ms
    /// since the epoch; 0: its last report was not a wait): that report went
    /// to the Chief quietly, and the run the work's notice starts reports as
    /// usual (brain/spawns.rs `finish_sub`, tests/subagent_waiting.rs).
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub waiting_ms: u64,
    /// When the tick last read a held subagent's background work.
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub waiting_checked_ms: u64,
    /// Pending inbox wakes recorded before this child's event cursor.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub waiting_wakes: Vec<(String, u64)>,
    /// Its background work still pending at its last run end: acpmux
    /// process ids (`process_update` running) and daemon task ids
    /// (`bg-…` from `bg_start`, until their notice).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub background: Vec<String>,
    /// Process or daemon task and (if known) its tool call. Keep the
    /// binding through exit, since the notice may start a later turn.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub report_tasks: Vec<(String, Option<String>)>,
    /// A later process preview or metadata refresh is not a launch.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub other_processes: Vec<String>,
    /// Notifications still pending at this exact event cursor.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub report_group: Option<(u64, TaskGroup)>,
    /// Its last report's first words, kept after the report is logged, for
    /// `<open-items>`.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub last_report: String,
    /// When its last report came (ms since the epoch), for `<open-items>`.
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub reported_ms: u64,
    /// When a Chief post last named it (ms since the epoch): its last report
    /// was told when this is not before `reported_ms`.
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub told_ms: u64,
}

/// How many tell keys a subagent keeps for dedupe.
pub const TELL_KEYS_KEPT: usize = 64;

/// A message for a subagent that has not reached it yet.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct InboxMessage {
    pub text: String,
    /// The run that requested this work. None for a resume prompt,
    /// a peer update, and older hosts' unscoped messages.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub assignment: Option<QueuedAssignment>,
    /// A required continuation runs before the next assignment and
    /// never shares its prompt with another chat.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub continuation: bool,
    /// When the Chief sent it (ms since the epoch).
    #[serde(default)]
    pub at_ms: u64,
}

/// Keep a queued tell and its recipients in one durable record. It
/// becomes the active assignment only when its own prompt is accepted.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct QueuedAssignment {
    pub run: (String, String),
    pub answers: Vec<String>,
}

impl SubRecord {
    /// A waiting child may have reopened before the quiet update
    /// reached the log. The wait belongs to that same assignment.
    pub(crate) fn continuing(&self) -> bool {
        !self.cancelled
            && (self.waiting_ms != 0
                || self.moving.is_some()
                || self.resume_attempts > 0
                || !self.fleet_wait.is_empty()
                || self.inbox.iter().any(|m| m.continuation))
    }

    /// A paused run may still be delivering its cancellation. Do not
    /// reassign its report. A resume instruction before a required
    /// continuation belongs with it, never with the next assignment.
    pub(crate) fn inbox_batch(&self) -> usize {
        if let Some(end) = self
            .inbox
            .iter()
            .take_while(|m| m.assignment.is_none())
            .position(|m| m.continuation)
        {
            return if self.at_work() || self.waiting() {
                0
            } else {
                end + 1
            };
        }
        let Some(assignment) = self.inbox.iter().find_map(|m| m.assignment.as_ref()) else {
            return self.inbox.len();
        };
        if self.at_work() || self.continuing() {
            return 0;
        }
        self.inbox
            .iter()
            .take_while(|m| m.assignment.as_ref().is_none_or(|a| a == assignment))
            .count()
    }

    pub(crate) fn bound_process_history(processes: &mut Vec<String>) {
        let excess = processes.len().saturating_sub(2 * Self::BACKGROUND_KEPT);
        processes.drain(..excess);
    }
    pub(crate) const BACKGROUND_KEPT: usize = 64;

    pub(crate) fn begin_assignment(&mut self, assignment: QueuedAssignment) {
        self.preserve_result();
        if self.stopped && self.report.is_some() {
            self.replace_report(None);
        }
        self.stopped = false;
        self.continuation_result = None;
        // A new assignment can reuse the same session while an earlier
        // server still runs. Its preview, exit and task notice stay with
        // the old work. A same-chat continuation still owns its waits.
        let same_work = self.report_run.as_ref().is_some_and(|run| {
            run == &assignment.run || (run.0 == assignment.run.0 && self.continuing())
        });
        if !same_work {
            self.waiting_wakes.clear();
            self.report_tasks.clear();
            self.other_processes.append(&mut self.background);
            Self::bound_process_history(&mut self.other_processes);
            self.report_group = None;
        }
        self.answers = assignment.answers;
        self.report_run = Some(assignment.run);
    }
}

/// A subagent's permission request that waits for an answer.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingPermission {
    pub id: String,
    pub request: Value,
    /// The conversation owner acknowledged this request's Home card.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub home_message: Option<String>,
    /// A disabled rollout retired this card; the same request must not reopen it.
    #[serde(default)]
    pub home_closed: bool,
    /// The asking subagent's task as it read when the request came (its
    /// title): the Home card says who asked. Kept with the request, so a
    /// later rename never changes the card the owner acknowledged.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asked_by: Option<String>,
}

fn is_zero(n: &u32) -> bool {
    *n == 0
}

fn is_zero_i64(n: &i64) -> bool {
    *n == 0
}

fn is_zero_u64(n: &u64) -> bool {
    *n == 0
}

/// What a queued subagent starts with: its task, directory, effort and
/// security floor (`Some("ask")` under the spawn floor).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct QueuedLaunch {
    pub task: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub floor: Option<String>,
    /// The harness it starts on (a subagent moved off a harness whose
    /// account hit a usage limit); None: the engine of now.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub harness: Option<String>,
    /// The model its spawn chose (`spawn(model)`); None: the engine's.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
}

/// Files awaiting a streamed upload. The manifest survives a Chief restart;
/// the bytes remain on disk instead of entering the outbox JSON.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingMedia {
    pub path: std::path::PathBuf,
    pub mime_type: String,
    pub image_syntax: Option<std::ops::Range<usize>>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct OutboxEntry {
    pub conversation: String,
    pub idempotency_key: String,
    pub op: Op,
    /// Requests seen at enqueue survive the turn and a host restart.
    /// Local metadata only, outside the owner's op fingerprint.
    #[serde(default, alias = "tool_post", skip_serializing_if = "Option::is_none")]
    pub coverage: Option<PostCoverage>,
    /// These messages reopened through an owner action after this
    /// post was queued. Keep its wire contents and idempotency intact,
    /// but a later acknowledgement cannot answer the new attempt.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub reopened: Vec<String>,
    /// Set after one retry of an `agent_rate` reject.
    #[serde(default)]
    pub rate_retried: bool,
    /// Not sent before this time (ms since the epoch); set with `rate_retried`.
    #[serde(default)]
    pub not_before: Option<u64>,
    /// Sent to the owner at least once: its key's content is fixed (never coalesced).
    #[serde(default)]
    pub attempted: bool,
    /// `agent_rate` refusals so far; the backoff grows with them (G11).
    #[serde(default)]
    pub rate_attempts: u32,
    /// A reply with link cards waits for their previews until this time (ms
    /// since the epoch), or until they arrive; then it goes as it is (a card
    /// without a preview carries its URL only).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub previews_until: Option<u64>,
    /// A reply split into link cards keeps its original text here: when the
    /// owner refuses the cards, that text goes instead, unchanged, under a
    /// new key (a reply is never dropped).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub plain_text: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub pending_media: Vec<PendingMedia>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PostCoverage {
    /// Set for an intermediate tool post. A turn's final result can
    /// settle its own notice and suppress a second answer on recovery.
    #[serde(default, alias = "turn", skip_serializing_if = "Option::is_none")]
    pub progress_turn: Option<String>,
    /// Only successful foreground answers can become invisible
    /// completions when a queued tool post finally succeeds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub final_session: Option<String>,
    /// Sealed Pi answers have their own retry key. Match only the
    /// exact turn that issued the pending tool, never a later session.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recovered_turn: Option<String>,
    pub seen: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ToolReply {
    pub conversation: String,
    pub answers: Vec<String>,
    pub text: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingTurn {
    /// Committed before acknowledging Stop, even if the worker is still cancelling.
    #[serde(default)]
    pub owner_stopped: bool,
    /// Unacknowledged steer messages. The source stays in the conversation.
    /// A process restart cannot safely assume a missing receipt means refusal.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub pending_steer: Vec<(u64, String)>,
    /// Delivery was confirmed, but earlier or later receipts in this
    /// group are still outstanding. Keyed by the conversation sequence.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub confirmed_steer: BTreeMap<u64, (Item, String)>,
    /// The reply's idempotency key and client_msg_id. Empty while the turn's
    /// messages are being logged (the key needs the first one's stamp).
    pub key: String,
    pub conversation: Option<String>,
    /// The turn's acpmux session name.
    pub session: String,
    /// The turn's acpmux session id, once the worker created it: a host that
    /// stops mid-turn folds what the session did since `after` at the next
    /// start (section 7: everything the agent does is logged), instead of
    /// killing it unread.
    #[serde(default)]
    pub session_id: Option<String>,
    /// The last event seq of the session already folded into the log.
    #[serde(default)]
    pub after: u64,
    /// The log length before the turn's messages were appended. Saved before
    /// the first append, so a restart can tell which of them reached the log
    /// and never logs one twice.
    #[serde(default)]
    pub first_id: Option<u64>,
    /// Hosts before audit round 2 saved only each item's conversation seq;
    /// read when `items` is empty.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub seqs: Vec<Option<u64>>,
    /// Where each item the turn started with came from, in log order.
    #[serde(default)]
    pub items: Vec<Item>,
    /// Items delivered between tool calls (section 7), each batch logged at
    /// its own position.
    #[serde(default)]
    pub mid: Vec<Batch>,
    /// Watchdog entries actually settled by this turn's send tool.
    /// A retraction or a Home replacement is not proof of delivery.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub sent_progress: BTreeMap<String, u64>,
    /// Last acknowledged plain-text tool post, scoped to this exact
    /// turn and question set. A later correction is a new obligation.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_reply: Option<ToolReply>,
    /// E22: the ids of the messages the reply answers: the turn's own and
    /// the steered ones, and for a subagent's report the messages of the
    /// turn that spawned it.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub answers: Vec<String>,
}

impl PendingTurn {
    /// The items the turn started with (the old `seqs` form included).
    pub fn opening(&self) -> Vec<Item> {
        if !self.items.is_empty() {
            return self.items.clone();
        }
        self.seqs
            .iter()
            .map(|seq| Item {
                seq: *seq,
                // This pre-provenance format names no other person: the
                // owner's (the Chief never asks, 2026-10-20).
                ..Item::default()
            })
            .collect()
    }
}

/// One logged item's source, so a restart can finish its bookkeeping: a
/// human message moves the read cursor, a child's report marks the child
/// reported (else reconcile would queue the same report again).
/// `requires_approval` (another person's text: its turn's local effects
/// are refused) is stored as `other_person`. Records of older builds stored
/// `requires_approval`, true also for the owner's own turns that only had
/// unknown provenance; a resume carried it forward, so one old record gated
/// every turn after each restart (2026-10-20). Their key is ignored: they
/// read as the owner's.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Item {
    /// A confirmed steer may need its relay waiter rebuilt after restart.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub report: bool,
    /// The conversation seq of a human message.
    #[serde(default)]
    pub seq: Option<u64>,
    /// A child's report.
    #[serde(default)]
    pub child: Option<ChildRef>,
    /// Subagents' reports (section 9): the spawn and each subagent's floor.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spawn: Option<SpawnRef>,
    /// The human message's images (never their bytes): the pending turn
    /// keeps them so a restart can still describe them.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<crate::brain::images::ImageRef>,
    /// The side conversation of a human message (None: the main one).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conversation: Option<String>,
    /// The human message's id (a side floor's crash dedupe).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    /// A paired device sent the message (or the resume note of such a turn).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub remote: bool,
    /// The message came from someone other than the Chief's owner, or the
    /// resumed turn otherwise required approval for effects.
    #[serde(
        default,
        rename = "other_person",
        skip_serializing_if = "std::ops::Not::not"
    )]
    pub requires_approval: bool,
    /// Only explicit agent FYIs qualify. Older turns stay actionable.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub agent_fyi: bool,
    /// The resume note of a cut turn: a cut resume turn resumes again.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub resume: bool,
    /// The resume note's cut messages (their full text), for a resume turn
    /// that is cut again.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub cut: Vec<String>,
    /// A host note (a watch that fired, a wake, another Chief's message): a
    /// turn it woke and a restart cut runs again, as for a human message.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub note: bool,
}

/// A cut turn to run again (`HostState::resumes`).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Resume {
    /// The handoff that may still resolve this request, and the IDs
    /// a later interruption must retain even after this session closes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_session: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub answers: Vec<String>,
    /// The side conversation (None: the main one).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conversation: Option<String>,
    /// The cut turn had a paired device's message: the resume turn asks for
    /// every local effect, as that turn did.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub remote: bool,
    /// The cut turn carried another person's text: the resume turn refuses
    /// its local effects too.
    #[serde(
        default,
        rename = "other_person",
        skip_serializing_if = "std::ops::Not::not"
    )]
    pub requires_approval: bool,
    /// Only explicit agent FYIs qualify. Older turns stay actionable.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub agent_fyi: bool,
    /// The full text of the cut turn's human messages, in log order: the
    /// resume turn's new messages carry them after the note (they are in
    /// the log already and are not logged again).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub messages: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpawnRef {
    pub spawn: String,
    /// (subagent id, receipt identifying this result). Older receipts
    /// are the event cursor of the turn that produced the result.
    pub subs: Vec<(String, u64)>,
    /// The report came from a subagent spawned under the spawn floor
    /// (another person's turn): the turn that reads it refuses local effects.
    #[serde(
        default,
        rename = "other_person",
        skip_serializing_if = "std::ops::Not::not"
    )]
    pub requires_approval: bool,
    /// The user stopped the subagent: its report is logged with the next
    /// turn and starts none (the reference client's stopped report).
    #[serde(default)]
    pub quiet: bool,
}

impl HostState {
    /// Marks the subagents of a logged report reported.
    pub fn spawn_logged(&mut self, r: &SpawnRef) {
        if let Some(record) = self.spawns.get_mut(&r.spawn) {
            record.delivered = true;
            for (id, floor) in &r.subs {
                let Some(sub) = record.subs.iter_mut().find(|s| &s.id == id) else {
                    continue;
                };
                if !r.quiet && sub.previous_results.remove(floor).is_some() {
                    continue;
                }
                if (sub.status == SubStatus::Done
                        || (sub.status == SubStatus::Running && sub.reopened && sub.report.is_some()))
                    // An older steer receipt or replay of an interrupted
                    // turn cannot consume the child's newer completion.
                    && sub.report_floor() == *floor
                    && sub.stopped == r.quiet
                {
                    sub.replace_report(None);
                    // An independent run can start before Chief reads the
                    // previous final result. Release that assignment without
                    // stopping the new run. A wait update still owes a result,
                    // even while its follow-up is running.
                    if sub.status == SubStatus::Done {
                        sub.status = SubStatus::Reported;
                    }
                    if !sub.continuing() {
                        sub.report_run = None;
                        sub.continuation_result = None;
                        sub.stopped = false;
                    }
                }
            }
        }
        self.prune_spawns();
    }

    /// Drops the oldest finished spawn metadata while retaining active work
    /// and a bounded recent window for report-thread routing.
    pub fn prune_spawns(&mut self) -> usize {
        let excess = self.spawns.len().saturating_sub(SPAWNS_KEPT);
        if excess == 0 {
            return 0;
        }
        let mut finished: Vec<(String, u64)> = self
            .spawns
            .iter()
            .filter(|(_, record)| {
                record.subs.iter().all(|sub| {
                    sub.previous_results.is_empty()
                        && (sub.cancelled || (sub.inbox.is_empty() && !sub.continuing()))
                        && (sub.cancelled
                            || sub.status == SubStatus::Reported
                            || (sub.status == SubStatus::Done && sub.stopped))
                })
            })
            .map(|(id, record)| (id.clone(), record.started_ms))
            .collect();
        finished.sort_by(|left, right| left.1.cmp(&right.1).then_with(|| left.0.cmp(&right.0)));
        let remove = excess.min(finished.len());
        for (id, _) in finished.into_iter().take(remove) {
            self.spawns.remove(&id);
        }
        remove
    }

    /// Subagents whose automatic continue (auto_resume.rs) was planned but
    /// not sent, with the planned attempt: the run ended, `resume_attempts`
    /// is set, and the Chief has not paused or cancelled it. The plan's
    /// backoff or network wait is a thread that dies with the host, so a
    /// restarted host re-arms these.
    pub fn pending_auto_resumes(&self) -> Vec<(String, u32)> {
        let mut pending: Vec<(String, u32)> = self
            .spawns
            .values()
            .flat_map(|r| &r.subs)
            .filter(|s| {
                s.resume_attempts > 0
                    && matches!(s.status, SubStatus::Done | SubStatus::Reported)
                    && !s.paused
                    && !s.cancelled
            })
            .map(|s| (s.id.clone(), s.resume_attempts))
            .collect();
        pending.sort();
        pending
    }

    /// The subagent `id` and its spawn id.
    pub fn sub(&self, id: &str) -> Option<(&String, &SubRecord)> {
        self.spawns
            .iter()
            .find_map(|(k, r)| r.subs.iter().find(|s| s.id == id).map(|s| (k, s)))
    }

    pub fn sub_mut(&mut self, id: &str) -> Option<&mut SubRecord> {
        self.spawns
            .values_mut()
            .find_map(|r| r.subs.iter_mut().find(|s| s.id == id))
    }

    /// The subagent whose session is `session_id`.
    pub fn sub_by_session(&self, session_id: &str) -> Option<String> {
        self.spawns.values().find_map(|r| {
            r.subs
                .iter()
                .find(|s| s.session_id.as_deref() == Some(session_id))
                .map(|s| s.id.clone())
        })
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChildRef {
    pub session_id: String,
    /// The child's floor once this report is logged.
    pub floor: u64,
}

/// Items logged together between two tool calls of a running turn.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Batch {
    /// The log length before the batch's first append.
    pub at: u64,
    pub items: Vec<Item>,
    /// Every item is in the log.
    #[serde(default)]
    pub done: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ChildStatus {
    /// A turn runs, or ended and its report is not in the log yet.
    Running,
    /// Its last report is in the log.
    Reported,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChildRecord {
    pub name: String,
    pub status: ChildStatus,
    /// The session's event seq at its previous turn end: the next report is
    /// folded from the events after it.
    #[serde(default)]
    pub floor: u64,
}

/// Where `HostState` is kept. Attached to a chat (`attach`, which the brain
/// does), it is the chat database's `state` table; before that, `path` is
/// the old `host.json`: `save` writes it (tests use that to build an old
/// home) and `attach` imports it once.
pub struct StateFile {
    path: PathBuf,
    chat: Option<Arc<OptChat>>,
    /// The JSON of each stored field, as last committed: `writes` sends only
    /// the fields that changed.
    saved: Mutex<BTreeMap<String, String>>,
}

impl std::fmt::Debug for StateFile {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StateFile")
            .field("path", &self.path)
            .field("attached", &self.chat.is_some())
            .finish()
    }
}

/// The state's fields as `(host/<field>, JSON)`.
fn fields(state: &HostState) -> BTreeMap<String, String> {
    match serde_json::to_value(state) {
        Ok(Value::Object(map)) => map
            .into_iter()
            .map(|(k, v)| (format!("{HOST_PREFIX}{k}"), v.to_string()))
            .collect(),
        _ => BTreeMap::new(),
    }
}

impl StateFile {
    /// Where a turn's attached files are saved (`brain::files`): the
    /// `attachments` folder beside the state, in the Chief's home.
    pub fn attachments_dir(&self) -> PathBuf {
        self.path
            .parent()
            .unwrap_or_else(|| Path::new("."))
            .join("attachments")
    }

    /// The Chief's home (`$MUX_HOME`): the state is `<home>/optchat/host.json`
    /// (paths.rs), so its folder's parent.
    pub fn mux_home(&self) -> PathBuf {
        let optchat = self.path.parent().unwrap_or_else(|| Path::new("."));
        optchat.parent().unwrap_or(optchat).to_path_buf()
    }

    pub fn new(path: &Path) -> StateFile {
        StateFile {
            path: path.to_owned(),
            chat: None,
            saved: Mutex::new(BTreeMap::new()),
        }
    }

    /// Keeps the state in `chat`'s database from now on. A database with no
    /// host state yet takes the old `host.json` (when there is one) in one
    /// transaction, and the file is renamed `host.json.imported`; a later
    /// start finds the state in the database and leaves any file alone.
    pub fn attach(mut self, chat: Arc<OptChat>) -> StateFile {
        let rows = match chat.state_prefix(HOST_PREFIX) {
            Ok(rows) => rows,
            Err(e) => {
                crate::log::log(format!(
                    "reading the host state: {e}; starting from it empty"
                ));
                Vec::new()
            }
        };
        let mut saved: BTreeMap<String, String> = rows.into_iter().collect();
        if saved.is_empty() && self.path.exists() {
            let old = self.load_json();
            let writes: Vec<StateWrite> = fields(&old)
                .into_iter()
                .map(|(k, v)| (k, Some(v)))
                .collect();
            match chat.put_state(&writes) {
                Ok(()) => {
                    saved = writes
                        .into_iter()
                        .filter_map(|(k, v)| Some((k, v?)))
                        .collect();
                    let kept = self.path.with_extension("json.imported");
                    if let Err(e) = std::fs::rename(&self.path, &kept) {
                        crate::log::log(format!("renaming {}: {e}", self.path.display()));
                    }
                    crate::log::log(format!(
                        "moved the host state from {} into the memory database",
                        self.path.display()
                    ));
                }
                Err(e) => crate::log::log(format!(
                    "moving {} into the memory database failed: {e}",
                    self.path.display()
                )),
            }
        }
        self.saved = Mutex::new(saved);
        self.chat = Some(chat);
        self
    }

    /// The saved state; nothing saved is the empty state, an unreadable
    /// field is reported and the state starts empty (every entry is
    /// replayable).
    pub fn load(&self) -> HostState {
        if self.chat.is_none() {
            return self.load_json();
        }
        let saved = self
            .saved
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut object = serde_json::Map::new();
        for (k, v) in saved.iter() {
            let Some(field) = k.strip_prefix(HOST_PREFIX) else {
                continue;
            };
            match serde_json::from_str::<Value>(v) {
                Ok(value) => {
                    object.insert(field.to_owned(), value);
                }
                Err(e) => crate::log::log(format!("host state field {field} is unreadable ({e})")),
            }
        }
        serde_json::from_value(Value::Object(object)).unwrap_or_else(|e| {
            crate::log::log(format!(
                "the host state is unreadable ({e}); starting from an empty state"
            ));
            HostState::default()
        })
    }

    /// The writes that bring the stored state to `state`: changed fields
    /// only, removed ones deleted. Pure; `committed` records them once the
    /// caller's transaction is in.
    pub fn writes(&self, state: &HostState) -> Vec<StateWrite> {
        let saved = self
            .saved
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let now = fields(state);
        let mut out: Vec<StateWrite> = now
            .iter()
            .filter(|(k, v)| saved.get(*k) != Some(*v))
            .map(|(k, v)| (k.clone(), Some(v.clone())))
            .collect();
        out.extend(
            saved
                .keys()
                .filter(|k| !now.contains_key(*k))
                .map(|k| (k.clone(), None)),
        );
        out
    }

    /// `writes` reached the database.
    pub fn committed(&self, writes: &[StateWrite]) {
        let mut saved = self
            .saved
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        for (k, v) in writes {
            if !k.starts_with(HOST_PREFIX) {
                continue;
            }
            match v {
                Some(v) => saved.insert(k.clone(), v.clone()),
                None => saved.remove(k),
            };
        }
    }

    /// Saves `state` (and `extra` writes, such as fold positions) in one
    /// transaction; before `attach`, writes the old `host.json`.
    pub fn save_with(&self, state: &HostState, extra: Vec<StateWrite>) -> io::Result<()> {
        let Some(chat) = &self.chat else {
            return self.save_json(state);
        };
        let mut writes = self.writes(state);
        writes.extend(extra);
        if writes.is_empty() {
            return Ok(());
        }
        chat.put_state(&writes).map_err(io::Error::other)?;
        self.committed(&writes);
        Ok(())
    }

    pub fn save(&self, state: &HostState) -> io::Result<()> {
        self.save_with(state, Vec::new())
    }

    fn load_json(&self) -> HostState {
        match std::fs::read(&self.path) {
            Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_else(|e| {
                crate::log::log(format!(
                    "{} is unreadable ({e}); starting from an empty state",
                    self.path.display()
                ));
                HostState::default()
            }),
            Err(e) if e.kind() == io::ErrorKind::NotFound => HostState::default(),
            Err(e) => {
                crate::log::log(format!(
                    "reading {}: {e}; starting from an empty state",
                    self.path.display()
                ));
                HostState::default()
            }
        }
    }

    /// The old format: through a temporary file (0600), fsynced, renamed
    /// into place, the directory fsynced.
    fn save_json(&self, state: &HostState) -> io::Result<()> {
        let tmp = self
            .path
            .with_extension(format!("json.{}.tmp", std::process::id()));
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp)?;
        file.write_all(&serde_json::to_vec(state).map_err(io::Error::other)?)?;
        file.write_all(b"\n")?;
        file.sync_all()?;
        std::fs::rename(&tmp, &self.path)?;
        if let Some(dir) = self.path.parent() {
            std::fs::File::open(dir)?.sync_all()?;
        }
        Ok(())
    }
}

/// A turn's marked view prefix: its byte length and `trace::hash`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct MarkRecord {
    pub bytes: usize,
    pub hash: String,
}

impl MarkRecord {
    pub fn of(prefix: &str) -> MarkRecord {
        MarkRecord {
            bytes: prefix.len(),
            hash: crate::trace::hash(prefix),
        }
    }

    /// The same prefix of `view`, when `view` still starts with it.
    pub fn prefix_of<'a>(&self, view: &'a str) -> Option<&'a str> {
        let prefix = view.get(..self.bytes)?;
        (crate::trace::hash(prefix) == self.hash).then_some(prefix)
    }
}

/// `optchat_core::Frozen` as saved: the view's parts and its unbuilt parts by
/// name (`id+n`).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct FrozenRecord {
    pub parts: Vec<String>,
    pub front: u64,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub unbuilt: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub previews: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub cuts: Vec<u64>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub starts: Vec<u64>,
}

fn node_names(parts: &[optchat_core::NodeId]) -> Vec<String> {
    parts.iter().map(|p| p.name()).collect()
}

/// Parts by name; None when one does not parse.
pub fn parse_nodes(names: &[String]) -> Option<Vec<optchat_core::NodeId>> {
    names
        .iter()
        .map(|name| {
            let (id, n) = name.split_once('+')?;
            optchat_core::NodeId::from_name(id.parse().ok()?, n.parse().ok()?)
        })
        .collect()
}

impl FrozenRecord {
    pub fn of(frozen: &optchat_core::Frozen) -> FrozenRecord {
        FrozenRecord {
            parts: node_names(&frozen.parts),
            front: frozen.front,
            unbuilt: node_names(&frozen.unbuilt),
            previews: node_names(&frozen.previews),
            cuts: frozen.cuts.clone(),
            starts: frozen.starts.clone(),
        }
    }

    /// The record as optchat-core takes it; None when a part does not parse
    /// (then the turn renders a new view).
    pub fn frozen(&self) -> Option<optchat_core::Frozen> {
        Some(optchat_core::Frozen {
            parts: parse_nodes(&self.parts)?,
            front: self.front,
            unbuilt: parse_nodes(&self.unbuilt)?,
            previews: parse_nodes(&self.previews)?,
            cuts: self.cuts.clone(),
            starts: self.starts.clone(),
        })
    }
}

#[cfg(test)]
mod auto_resume_tests {
    #[test]
    fn unresolved_side_threads_survive_route_churn_and_restart() {
        let mut state = HostState {
            open_answers: vec!["pending".into()],
            carry_answers: vec!["carried".into()],
            last_answers: vec!["late".into()],
            relay_waiters: [("relay".into(), "room".into())].into(),
            ..Default::default()
        };
        state.spawns.insert(
            "batch".into(),
            SpawnRecord {
                subs: vec![SubRecord {
                    answers: vec!["working".into()],
                    status: SubStatus::Running,
                    ..Default::default()
                }],
                ..Default::default()
            },
        );
        for id in ["pending", "carried", "relay", "working", "late", "old"] {
            state.note_side_thread("room", id, "original");
            state.note_root(id, "original");
        }
        let churn = |state: &mut HostState| {
            for i in 0..=super::MESSAGE_ROOTS_KEPT {
                state.note_side_thread("busy", &i.to_string(), "other");
                state.note_root(&i.to_string(), "other");
            }
        };
        churn(&mut state);
        let mut restored: HostState =
            serde_json::from_slice(&serde_json::to_vec(&state).unwrap()).unwrap();
        for id in ["pending", "carried", "relay", "working", "late"] {
            assert_eq!(restored.side_root("room", id), Some("original"), "{id}");
            assert_eq!(restored.root_of(id), "original", "{id}");
        }
        assert!(restored.side_root("room", "old").is_none());
        restored.spawns.clear();
        restored.open_answers.clear();
        restored.carry_answers.clear();
        restored.last_answers.clear();
        restored.relay_waiters.clear();
        churn(&mut restored);
        assert!(restored.side_threads.len() <= super::MESSAGE_ROOTS_KEPT);
        assert_eq!(restored.root_of("pending"), "pending");
        assert!(restored.side_root("room", "pending").is_none());
    }

    use super::{HostState, SpawnRecord, SubRecord, SubStatus};

    fn sub(id: &str, status: SubStatus, attempts: u32) -> SubRecord {
        SubRecord {
            id: id.to_owned(),
            status,
            resume_attempts: attempts,
            ..SubRecord::default()
        }
    }

    #[test]
    fn a_planned_continue_survives_a_host_restart() {
        let mut state = HostState::default();
        let mut paused = sub("a5", SubStatus::Done, 1);
        paused.paused = true;
        let mut cancelled = sub("a6", SubStatus::Reported, 1);
        cancelled.cancelled = true;
        state.spawns.insert(
            "spawn-1".to_owned(),
            SpawnRecord {
                subs: vec![
                    sub("a1", SubStatus::Done, 2),
                    sub("a2", SubStatus::Reported, 1),
                    sub("a3", SubStatus::Running, 1),
                    sub("a4", SubStatus::Done, 0),
                    paused,
                    cancelled,
                ],
                ..SpawnRecord::default()
            },
        );
        let saved = serde_json::to_vec(&state).unwrap();
        let restarted: HostState = serde_json::from_slice(&saved).unwrap();
        assert_eq!(
            restarted.pending_auto_resumes(),
            vec![("a1".to_owned(), 2), ("a2".to_owned(), 1)]
        );
    }
}

#[cfg(test)]
mod spawn_retention_tests {
    use super::{HostState, SpawnRecord, SpawnRef, SubRecord, SubStatus};
    const EXPECTED_SPAWNS: usize = 256;

    fn finished(id: &str, started_ms: u64) -> (String, SpawnRecord) {
        (
            id.to_owned(),
            SpawnRecord {
                started_ms,
                delivered: true,
                subs: vec![SubRecord {
                    id: id.to_owned(),
                    status: SubStatus::Reported,
                    ..SubRecord::default()
                }],
                ..SpawnRecord::default()
            },
        )
    }

    #[test]
    fn legacy_carried_message_above_an_unlogged_gap_stays_in_its_chat() {
        let saved = HostState {
            conversation: Some("home".into()),
            carry_answers: vec!["side_q".into()],
            side: [(
                "side".into(),
                super::SideFloor {
                    seq: 1,
                    logged_ahead: [(3, "side_q".into())].into(),
                    ..Default::default()
                },
            )]
            .into(),
            ..Default::default()
        };
        assert_eq!(saved.carried_in(Some("side")), ["side_q"]);
        assert!(saved.carried_in(Some("home")).is_empty());
    }

    #[test]
    fn logging_a_report_bounds_finished_spawn_metadata_but_keeps_active_work() {
        let mut state = HostState::default();
        for n in 0..(EXPECTED_SPAWNS as u64 + 2) {
            let (id, record) = finished(&format!("s{n}"), n);
            state.spawns.insert(id, record);
        }
        state.spawns.insert(
            "active".to_owned(),
            SpawnRecord {
                subs: vec![SubRecord {
                    id: "a-active".to_owned(),
                    status: SubStatus::Running,
                    ..SubRecord::default()
                }],
                ..SpawnRecord::default()
            },
        );
        let newest = format!("s{}", EXPECTED_SPAWNS as u64 + 1);

        state.spawn_logged(&SpawnRef {
            spawn: newest.clone(),
            subs: vec![("s256".to_owned(), 1)],
            requires_approval: false,
            quiet: false,
        });

        assert_eq!(state.spawns.len(), EXPECTED_SPAWNS);
        assert!(!state.spawns.contains_key("s0"));
        assert!(state.spawns.contains_key(&newest));
        assert!(state.spawns.contains_key("active"));
    }
}

#[cfg(test)]
mod security_tests {
    use super::{Item, PendingTurn, Resume, SpawnRef};

    #[test]
    fn old_approval_flags_are_dropped_and_another_person_round_trips() {
        // Records of older builds: an explicit old flag and a missing one.
        let old_item: Item = serde_json::from_str(r#"{"seq":1,"requires_approval":true}"#).unwrap();
        let old_resume: Resume =
            serde_json::from_str(r#"{"messages":["continue"],"requires_approval":true}"#).unwrap();
        let old_spawn: SpawnRef =
            serde_json::from_str(r#"{"spawn":"spawn-1","subs":[],"quiet":false}"#).unwrap();
        assert!(!old_item.requires_approval);
        assert!(!old_resume.requires_approval);
        assert!(!old_spawn.requires_approval);
        let legacy_turn = PendingTurn {
            seqs: vec![Some(7), None],
            ..PendingTurn::default()
        };
        let opening = legacy_turn.opening();
        assert!(opening.iter().all(|item| !item.requires_approval));

        let item = Item {
            requires_approval: true,
            ..Item::default()
        };
        let resume = Resume {
            requires_approval: true,
            ..Resume::default()
        };
        let spawn = SpawnRef {
            spawn: "spawn-1".to_owned(),
            subs: Vec::new(),
            requires_approval: true,
            quiet: false,
        };
        let item_again: Item = serde_json::from_slice(&serde_json::to_vec(&item).unwrap()).unwrap();
        let resume_again: Resume =
            serde_json::from_slice(&serde_json::to_vec(&resume).unwrap()).unwrap();
        let spawn_again: SpawnRef =
            serde_json::from_slice(&serde_json::to_vec(&spawn).unwrap()).unwrap();
        assert!(item_again.requires_approval);
        assert!(resume_again.requires_approval);
        assert!(spawn_again.requires_approval);
    }
}

/// A finished subagent whose outcome the person has not been told yet
/// (brain/outcome_ledger.rs).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Untold {
    /// The subagent's id (`a12`).
    pub id: String,
    /// When its report was delivered (ms since the epoch).
    pub since_ms: u64,
    /// Retry turns started for it so far.
    #[serde(default)]
    pub tries: u32,
    /// When the next check is due (ms since the epoch); None until a turn
    /// that saw its report has ended.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub due_ms: Option<u64>,
    /// The host post waiting for the conversation owner to take it. Keeping
    /// the key prevents a reconnect from posting the same report twice.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub posted_key: Option<String>,
    /// This report needs Chief judgment instead of a host-only post. This is
    /// true for ask-floor work, failures, and reports that leave an open
    /// question or decision.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub requires_chief: bool,
}

/// A person message of the Chief conversation that waits for a reply
/// (brain/reply_ledger.rs).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Awaiting {
    /// This host registered the row after excluding relay and inbox traffic.
    /// Rows written before that distinction need a history lookup on upgrade.
    #[serde(default)]
    pub sender_checked: bool,
    /// The message's id in the conversation.
    pub id: String,
    pub seq: u64,
    /// When it arrived (ms since the epoch).
    pub since_ms: u64,
    /// The start of its text, for the retry note and the failure note.
    #[serde(default)]
    pub preview: String,
    /// A terminal result is pending delivery. A refused post can
    /// require another notice, but never another execution.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub final_notice: Option<String>,
    /// Stable for delivery retries, distinct for a new explicit Retry.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice_key: Option<String>,
    /// A silent child completion must stay a Work::Done marker on
    /// delivery retries, without a thread or a visible text reply.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice_done_session: Option<String>,
    /// One delivery retry is allowed before waiting for new owner
    /// activity. A rejected notice cannot become a new prompt.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub notice_retried: bool,
    /// Next retained delivery, advanced with its durable outbox entry.
    /// A transport retry reuses that entry, never this next number.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub notice_generation: u32,
    /// Absent on older ledgers. A retry may never assume permission.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_requires_approval: Option<bool>,
    /// Retry turns started for it so far.
    #[serde(default)]
    pub tries: u32,
    /// When the next check is due (ms since the epoch); None while a turn
    /// that sees it is queued or running.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub due_ms: Option<u64>,
    /// Why the last turn left it unanswered (`NO_REPLY`, a silent end, an
    /// error, a refused post), for the retry note and the failure note.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub why: Option<String>,
}

/// The stopped reply batch retains the original turn's permission floor.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct StoppedReply {
    pub messages: Vec<Awaiting>,
    pub requires_approval: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdoptedReply {
    /// The tool post was acknowledged before this hand-off. A sealed
    /// answer must still settle the caller without posting it twice.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_reply: Option<ToolReply>,
    /// Match only a send made in the interrupted turn. A delayed
    /// acknowledgement can arrive while a different turn is running.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub turn_key: String,
    /// The live turn posted only the missing-receipt diagnostic.
    /// A later sealed answer is still owed, even after acknowledgement.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub warning_only: bool,
    /// Home acknowledged this turn's own final post. A child can
    /// still keep its caller open without reopening this delivery.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub final_posted: bool,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub sent_progress: BTreeMap<String, u64>,
    pub answers: Vec<String>,
    pub requires_approval: bool,
}
