//! Part of `Hub`; see `hub/mod.rs`. Every chat's inbox: another agent's message never becomes a
//! turn or steer of its own. Leo, 2026-10-29: "im the only one that steers... shouldn't some
//! of these messages like... you can turn on steer or queue or whatever?", "i feel like messages
//! should kinda act as pseudo threads within threads/side chats?" (a coordinator had 319 agent
//! messages queued as turns).
//!
//! A plain send's ([`plain_send`]: local or forwarded) text-only agent message (`digest.rs`
//! `agent_sender`, [`takes`]) goes to the inbox: an `inbox` record in a thread ([`thread_key`]:
//! `_meta.acpmux.topic` or `pr`, else sender plus first-line PR, else sender). Images, uploads,
//! slash commands, sub-session family, Web, team, supersede and steer-only sends, `cmux agent
//! message` and acpmux's own prompts (lane reports, task cards, pair releases, [`watch_wake`])
//! still queue.
//!
//! Those steer into a running turn only while no person's prompt waits behind it
//! ([`persons_prompt_waits`]; `turns.rs`, `steer_end.rs`); else they queue, `interrupt` stops
//! nothing, steer-only is refused (`promptWaits`). Leo, 2026-10-29: "but even if im just
//! queueing, your turn should still be ending". The person's steer, Send now and an inbox
//! digest's steer (`inbox_digest.rs`) still go in.
//!
//! Nor do they or a notice enter a turn the person's prompt started ([`persons_prompt`],
//! `TurnInfo::persons`; `agentInbox` off: they steer, `tests/send_steer.rs`): they run after it
//! (`steerOnly` refused: `personsTurn`); sub-session family still goes in. Leo, 2026-11-01:
//! "why do the x messages from y sessions seem to always piggyback on my messages instead of
//! going on their own".
//!
//! First work skips the inbox ([`first_work`]): the first agent message to an idle, never-run
//! chat (`lane-place --prompt-file`, `acpmux new` with a prompt) runs as its prompt, and its
//! sender becomes the delegator. [`FirstWork`] lets one of two win; no notice precedes it
//! (`inbox_review`); its provenance ([`FIRST_WORK`]) survives queueing and restarts. A lane got
//! its brief as a notice (2026-10-30) and read a thread, not its task.
//!
//! A review box (`review_box.rs`: `lane-place new --review`, or a `review.` tag) has no inbox
//! ([`review_box`]) and takes no agent steer or notice (`turns.rs`, `inbox_digest.rs`): messages
//! run as their own turns after the review (`digest.rs`); `interrupt` stops none. The person's
//! steer and Send now go in. A coordinator, 2026-10-30: "The reviewer then reads the thread
//! instead of reviewing and ends with no SHIP/BLOCK verdict."
//!
//! An agent without cmux tools (`agent_tools::left_out`: remote, `ACPMUX_AGENT_TOOLS=0`,
//! `--strict-mcp-config`) has no inbox ([`reads_inbox`]); a stray notice carries messages whole.
//! None of this needs `meshRelay.teamMessaging`: agents use `inbox_read`, `acpmux session inbox`,
//! or with it off `team_inbox`/`acpmux inbox` (`inbox_team_page.rs`).
//!
//! The agent gets ONE notice (`inbox_notice`), a line per thread with news ([`render`]), blockers
//! first; `inbox_read` (`_acpmux/inbox_thread`) reads and marks a thread, `inbox_reply`
//! (`_acpmux/inbox_reply`) answers in it. One in flight ([`Inbox::in_flight`]):
//!
//! - a running turn that steers, is under its cap (`turn_cap.rs`), has no person's prompt
//!   waiting and was not the person's: a steer at the next tool step, one per step. FYIs alone
//!   wait [`FLUSH_MS`] unless a non-FYI or a Stop's [`Inbox::due_now`] brings them (a
//!   coordinator took 204 of 305 notices in 24 h as steers, mostly FYIs, 2026-11-08); results
//!   wait [`STEER_COALESCE_MS`] unless a block, question or parent/delegator message comes
//!   ([`steers_at_once`]): each steer re-ran 1-3 KB of prompt hooks, and 3 results in 3 minutes
//!   were 3 steers (2026-11-21);
//! - the next such turn, at its start;
//! - an idle chat: ONE turn, at once for what the person's turn held ([`Inbox::held_by_person`]),
//!   else [`WAKE_DEBOUNCE_MS`] after the oldest waking message, or [`WARM_HOLD_MS`] if all are
//!   results that may wait ([`holds_wake`]). Waking: a blocker (`prompt_class.rs`), a report of
//!   work it gave, or an action from its lineage parent or `SessionMeta::delegator`. FYIs never
//!   wake or flush alone (cold cache), except a coordinator's held status at [`FLUSH_MS`]
//!   (`inbox_page_rule.rs`). A pending continuation (`auto_resume.rs` `continuation_pending`)
//!   defers it [`REFUSED_RETRY_MS`].
//!
//! An agent's `session/prompt` ends once the message is in the inbox (`delivered`, or
//! `heldInInbox`), holding nothing: waiting for the notice kept `send --no-wait` connections
//! open, 160 MB per 1000 sends (2026-11-19, `tests/inbox_delivery_settles.rs`; Leo's Mac
//! 2026-11-27: 1.5-2.4 GB daemons). Only a reply reader (`PromptOptions::reply_reader`: a waiting
//! `acpmux send`, `wakeOrFail`) waits, for `steered` or its turn's answer, while connected; a
//! close answers it ([`Inbox::carrying`]). Later fate: the inbox and log (`inbox_answered`).
//!
//! A notice is in once the writer confirms its prompt; then its messages are noticed
//! (`inbox_noticed`) and the next may go (behind a steer, after the agent took it). One that
//! fails leaves its messages new (`steer_withdrawn` if logged unwritten), retried after
//! [`REFUSED_RETRY_MS`] or at a turn's start or end. Its `inbox_answered` answers resends, also
//! after restarts and [`trim`] ([`Inbox::trimmed`]); pre-notice withdrawals answer withdrawn
//! ([`Inbox::removed`]); one during an unwritten notice waits (`inbox_settled`). Restarts keep
//! inboxes, closed chats' too, and re-notice what was new.
//!
//! Deadlines ([`Item::due`], `prompt_class::due_at`): block or question now, result 15 minutes,
//! FYI 60; in a cold chat a background/noise result gets 60 unless a page, FIRE, waited, or
//! from parent or delegator. Senders tighten only (`acpmux send --within 5m`,
//! `_meta.acpmux.within`, in provenance). The oldest deadline sends ONE notice with all news:
//! one turn per deadline at most. The accept answer names `dueAt`; NOW reads `overdue` from
//! `acpmux session inbox`. Leo, 2026-11-25: "is there a timeout where it can always check again
//! at some point, like a promise of "i'll respond within x minutes since this isn't urgent"".
//!
//! A program's FYI has no deadline; it rides the next notice (`inbox_ride_along.rs`).
//!
//! The timer is in memory: restarts review restored inboxes, a sweep runs every 10 minutes, and
//! a message a day past its deadline with no running turn expires to its sender
//! (`inbox_deadline.rs`). One per session ([`Inbox::timer`]), fires once; each arm aborts the
//! last; a turn's start (re-armed by `inbox_prompt_written`), a delivery, an empty review and a
//! close abort it; it holds hub and session weakly.

use super::*;
#[path = "inbox_admit.rs"]
mod admit;
pub(super) use admit::codex_unanswered;
#[path = "inbox_deadline.rs"]
pub(super) mod deadline;
#[path = "inbox_fold.rs"]
mod fold;
#[path = "inbox_point.rs"]
pub(super) mod inbox_point;
#[path = "inbox_page_rule.rs"]
pub(super) mod page_rule;
#[path = "inbox_reader.rs"]
pub(super) mod reader;
#[path = "inbox_restore.rs"]
mod restore;
#[path = "inbox_shown.rs"]
mod shown;
use shown::display_sender_name;
pub(crate) use shown::{address_of_shown, readdress};
#[path = "inbox_ride_along.rs"]
mod ride_along;
#[path = "inbox_surge.rs"]
mod surge;
#[path = "inbox_topic.rs"]
mod topics;
use crate::prompt_class::PromptClass;
use std::sync::Weak;
use std::sync::atomic::Ordering;
pub(super) use topics::topic as surge_topic;

/// The provenance kind of a notice.
pub const NOTICE_KIND: &str = "inbox_notice";

/// What every notice's prompt id starts with (`deliver_notice`).
const NOTICE_ID_PREFIX: &str = "inbox-notice-";
/// First-work provenance flag; only acpmux sets it (`prompt_provenance.rs`).
pub const FIRST_WORK: &str = "firstWork";
/// Idle wake delay: a burst is one turn.
pub const WAKE_DEBOUNCE_MS: u64 = 2_000;
/// A warm idle chat holds waking results ([`holds_wake`]) to batch as ONE turn.
/// Leo, 2026-11-26: "us not getting fucking swamped by our own fucking wake-ups, our own tool calls".
/// 24 h on a VM: 1,459 wake turns; 1,040 non-blocker, 384 followed within 5 min.
/// Ends at `cold_wake::cache_expires_at` so the turn reads warm.
pub const WARM_HOLD_MS: u64 = 5 * 60 * 1000;
/// A notice the chat refused is tried again no sooner than this.
pub const REFUSED_RETRY_MS: u64 = 30_000;
/// Min gap between FYI-only turns: at most four per hour; urgent classes still wake at once.
pub const FLUSH_MS: u64 = 15 * 60 * 1000;
/// Steers batch this long into ONE at a tool step; each re-runs prompt hooks (1-3 KB;
/// 2026-11-21: 3 results in 3 min interrupted one turn singly). [`steers_at_once`] and a
/// Stop's `due_now` skip it.
pub const STEER_COALESCE_MS: u64 = 2 * 60 * 1000;
/// Notice preview length, in chars.
const PREVIEW_CHARS: usize = 120;
/// Max text to hold whole ([`render`]).
const WHOLE_BYTES: usize = 4 * 1024;
/// Past [`WHOLE_BYTES`], a thread's newest message this small stays whole (`newest`) so the
/// transcript draws it at once ([`render`]).
const NEWEST_BYTES: usize = 8 * 1024;
/// Cap on [`NEWEST_BYTES`] parts per notice; threads past it show a preview.
const NEWEST_TOTAL_BYTES: usize = 32 * 1024;
/// Cap; oldest read drop; log keeps all.
pub(super) const KEEP: usize = 500;
/// Message text bytes a chat keeps in memory, as [`KEEP`].
pub(super) const KEEP_BYTES: usize = 2 * 1024 * 1024;
/// The client a notice goes under.
const CLIENT: &str = "acpmux";

/// One message in the inbox.
pub(super) struct Item {
    /// Archived for batch triage. An ordinary notice must never carry this item.
    pub(super) surge_held: bool,
    pub(super) prompt_id: String,
    /// Its notice; resends get its outcome.
    pub(super) notice: Option<String>,
    /// The notice's shared `inbox_answered` answer.
    pub(super) answered: Option<std::sync::Arc<super::queue::Answer>>,
    pub(super) thread: String,
    /// Its sender's name, and its session when it has one here (`sender_session`).
    pub(super) from: String,
    pub(super) from_session: Option<String>,
    /// Reply target (`question_replies::asker_of`); None if no token proved it.
    pub(super) asker: Option<String>,
    /// Shared sender identity (`intern_sender`).
    pub(super) sender: std::sync::Arc<Value>,
    pub(super) class: PromptClass,
    /// A report of work it gave: wakes like a parent's.
    pub(super) report: bool,
    /// `prompt_provenance::waited`: wakes; a parked machine never flushes.
    pub(super) waited: bool,
    /// The sender requested the receiver's cold batch with `--gather`.
    pub(super) gather: bool,
    /// Due watch wake (`cold_wake.rs` `due_wake`): burst window only.
    pub(super) watch_due: bool,
    pub(super) at: u64,
    /// `send --within`: tightens [`Item::due`].
    pub(super) within: Option<u64>,
    pub(super) text: String,
    /// Machine-readable report context; kept out of the visible words.
    pub(super) details: Option<Value>,
    /// Tool notice (`prompt_provenance::notice`); its thread draws as one.
    pub(super) tool_notice: Option<Value>,
    /// Fire notice: wakes, never an FYI; only with `surge_inbox_on`, else its class alone.
    pub(super) fire: bool,
    /// Page-rule wake verdict (`inbox_page_rule.rs`); None (unlisted/unreadable/restored)
    /// fails open.
    pub(super) verdict: Option<page_rule::Verdict>,
    /// A notice told the agent of it (or carries it now).
    pub(super) noticed: bool,
    /// The agent read it (`inbox_thread` with `markRead`).
    pub(super) read: bool,
    /// The waiting `session/prompt` that sent it, answered by its notice.
    answer: Option<Waiter>,
    /// Reply reader (`PromptOptions::reply_reader`), `true` once gone; None: no one waits
    /// (`question_replies.rs`).
    pub(super) reader: Option<tokio::sync::watch::Receiver<bool>>,
}

/// The waiting `session/prompt` of an inbox message.
type Waiter = tokio::sync::watch::Sender<Option<super::queue::Answer>>;

impl Inbox {
    /// The surge row's needYou as last journaled.
    pub(super) fn surge_counts_need_you(&self) -> u64 {
        self.surge_counts.lock().unwrap_or_else(|e| e.into_inner()).need_you()
    }
}

/// A session's inbox (`Session::inbox`).
#[derive(Default)]
pub struct Inbox {
    /// Folds of repeated alarms (page rule).
    pub(super) folds: page_rule::Folds,
    surge_rate: surge::SurgeRate,
    surge_counts: Arc<StdMutex<surge::Counts>>,
    pub(super) items: Vec<Item>,
    /// Unawaited replies, sent to askers at their turn's end (`question_replies.rs`).
    pub(super) replies_due: Vec<super::question_replies::ReplyDue>,
    /// In-flight notice: prompt id and carried ids; the next waits on it.
    pub(super) in_flight: Option<(String, Vec<String>)>,
    /// The idle chat's wake timer, or a running turn's FYI flush or steer retry.
    pub(super) timer: Option<tokio::task::AbortHandle>,
    /// Last refusal ms; 0 after a send or turn.
    pub(super) refused_at: u64,
    /// Notices refused in a row (`refused_retry_at`).
    pub(super) refusals: u32,
    /// Notices written to the agent, task unfinished: they went in.
    pub(super) written: Vec<String>,
    /// Unfinished notices + waiters, here so a close answers (`inbox_closed`).
    pub(super) carrying: Vec<Carry>,
    /// Ids withdrawn before any notice: a resend answers withdrawn.
    pub(super) removed: std::collections::HashSet<String>,
    /// Ids [`trim`] dropped: resends answer from log (`logged_inbox`).
    pub(super) trimmed: std::collections::HashSet<String>,
    /// Threads [`trim`] cut surge-held messages of; `inbox_thread_whole` reads the log.
    pub(super) held_evicted: std::collections::HashSet<String>,
    /// Per-thread fold count (`inbox_fold.rs`): counted, not listed.
    pub(super) folded: std::collections::HashMap<String, u64>,
    /// The threads some of whose messages left memory for the chat's archive file.
    pub(super) archived_threads: std::collections::HashSet<String>,
    /// Messages that left memory and are not in the archive file yet.
    pub(super) archive_pending: Vec<Value>,
    /// Notified on notice write/end or close; withdraws wait here (`inbox_settled`).
    pub(super) settled: Arc<tokio::sync::Notify>,
    /// Prompt holding first work ([`FirstWork`]) while it runs.
    pub(super) first: Option<String>,
    /// A person's turn held a notice (module docs): due as own turn when idle unless all FYI.
    /// Cleared by a notice.
    pub(super) held_by_person: bool,
    /// A Stop kept, or turn end answered, an unread notice (`cancel.rs`): due as own turn when
    /// idle. Cleared by a notice.
    pub(super) due_now: bool,
}

/// How [`Hub::inbox_route`] routes a prompt.
pub(super) enum Route {
    /// Into the inbox: its sender and class.
    Inbox(String, PromptClass, bool),
    /// The chat's first work, run as its prompt; the hold ends when this drops.
    First(FirstWork),
    /// As any prompt.
    Plain,
}

/// Prompt's first-work hold ([`Inbox::first`]); freed when it ends or is refused.
pub(super) struct FirstWork {
    session: Weak<Session>,
    prompt_id: String,
}

impl Drop for FirstWork {
    fn drop(&mut self) {
        let Some(session) = self.session.upgrade() else { return };
        let mut inbox = session.inbox();
        if inbox.first.as_deref() == Some(self.prompt_id.as_str()) {
            inbox.first = None;
        }
    }
}

/// A notice whose task has not finished (`Inbox::carrying`).
pub(super) struct Carry {
    pub(super) notice: String,
    pub(super) ids: Vec<String>,
    /// Steer: in flight till taken; one notice per tool step.
    steer: bool,
    waiters: Vec<(String, Waiter)>,
}

/// What [`Hub::inbox_unsend`] did with an inbox item.
pub(super) enum Unsend {
    /// Unwritten notice carries it: await, retry.
    Carried,
    /// No notice had carried it: it left the inbox.
    Unsent,
    /// A notice carried it: it stays.
    Noticed,
    /// The inbox no longer holds it (read and trimmed).
    Gone,
}

/// Whether a `session/prompt` is a plain send the inbox takes: `acpmux send` or MCP `send`,
/// direct or forwarded by a peer or mesh relay (lane-gh broker), with no supersede key, not
/// steer-only, no team message. Those and acpmux's own prompts keep the queue.
///
/// Forwards were queued until 2026-11-21: ~84 of 482 no-op wake turns in 48 h fleet-wide were
/// unclassified forwards (cmuxterm-hq#15820). Now unclassified is FYI; blockers still wake, and
/// the starter or first giver still prompts (`Hub::inbox_route`).
///
/// Not caller-provenance prompts (`prompt_provenance::of`), e.g. a `cmux agent message`
/// (`agents_chat_send`): its daemon keeps receipt and Stop hold, and the app's reply in place
/// answers its `user_message` (`app_reply_fits`); as a notice those broke.
pub(crate) fn plain_send(
    team: bool,
    supersede: bool,
    steer_only: bool,
    given_provenance: bool,
) -> bool {
    !team && !supersede && !steer_only && !given_provenance
}

/// Whether a prompt is a watch's wake (`_meta.acpmux.watchId`, `watch_timers.rs` `delivery`):
/// it queues as a turn. As an inbox FYI, a 15:31 wake ran at 16:38.
pub(crate) fn watch_wake(params: &Value) -> bool {
    params.pointer("/_meta/acpmux/watchId").and_then(Value::as_str).is_some()
}

/// Plain agent-message provenance: none, `agent_message`, `session_message` or a tool `notice`.
fn plain_kind(provenance: Option<&Value>) -> bool {
    match provenance.and_then(|p| p.get("kind")) {
        None => true,
        Some(kind) => matches!(
            kind.as_str(),
            Some("agent_message" | "session_message" | crate::prompt_provenance::NOTICE_KIND)
        ),
    }
}

/// Inbox item: an agent's text-only message, not Web, slash, family or notice.
pub(super) fn takes(
    agent: bool,
    released: bool,
    control: Control,
    blocks: &[Value],
    provenance: Option<&Value>,
) -> bool {
    agent
        && !released
        && control != Control::Web
        && !is_notice(provenance)
        && blocks.iter().all(|b| {
            b.get("type").and_then(Value::as_str) == Some("text")
                && b.as_object().is_some_and(|o| o.keys().all(|k| k == "type" || k == "text"))
        })
        && super::forum::slash_command(blocks).is_none()
        && !crate::prompt_uploads::any(blocks)
        && !super::subsession_guard::is_family_prompt(provenance)
}

/// Review box (`review_box.rs`): no inbox, no steers (`turns.rs`).
pub(super) fn review_box(session: &Session) -> bool {
    crate::review_box::of_meta(&session.meta.lock().unwrap_or_else(|e| e.into_inner()))
}

/// Agent has cmux tools (`inbox_read`, `hub/tools.rs`): not remote-origin nor with
/// `agent_tools::SWITCH_ENV` off.
pub(super) fn reads_inbox(session: &Session) -> bool {
    let switch = std::env::var_os(crate::agent_tools::SWITCH_ENV);
    !session.meta.lock().unwrap_or_else(|e| e.into_inner()).remote_origin
        && switch.is_none_or(|v| v != "0")
        && session.launched_with_tools.load(Ordering::SeqCst) != 2
}

/// Holds first work for `prompt_id` if the chat never ran, has nothing queued and no hold.
/// Taken under the inbox lock (one of two racers wins), then the chat is read, so a
/// finished first work counts.
fn first_work(session: &Arc<Session>, prompt_id: &str) -> Option<FirstWork> {
    {
        let mut inbox = session.inbox();
        if !inbox.items.is_empty() || inbox.first.is_some() {
            return None;
        }
        inbox.first = Some(prompt_id.to_owned());
    }
    let first = FirstWork { session: Arc::downgrade(session), prompt_id: prompt_id.to_owned() };
    let idle = session.meta.lock().unwrap_or_else(|e| e.into_inner()).turn_count == 0
        && session.turn().is_none()
        && session.queue.lock().unwrap_or_else(|e| e.into_inner()).is_empty();
    // Not idle: dropping `first` lets the hold go.
    idle.then_some(first)
}

/// Review box refuses others' steer-only.
pub(super) fn review_box_steer_refused() -> RpcError {
    RpcError::invalid_params(
        "steer.unavailable: a review box takes no other agent's steer; send without steer-only to queue behind its review",
    )
    .with_data(json!({"reason": "steer.unavailable", "turnCap": false, "reviewBox": true}))
}

/// Refuses others' steer-only while a person's prompt waits.
pub(super) fn prompt_waits_steer_refused() -> RpcError {
    RpcError::invalid_params(
        "steer.unavailable: a prompt waits behind the running turn; another agent's message goes in after it, so send without steer-only to queue",
    )
    .with_data(json!({"reason": "steer.unavailable", "turnCap": false, "promptWaits": true}))
}

/// See `prompt_provenance::notice`.
fn tool_notice_of(provenance: Option<&Value>) -> Option<Value> {
    provenance
        .filter(|p| crate::prompt_provenance::is_notice(Some(p)))
        .and_then(|p| p.get("notice"))
        .cloned()
}

/// Provenance notice, else parsed from text (`notice_read.rs`: relayed or old clients).
fn notice_of(provenance: Option<&Value>, text: &str) -> Option<Value> {
    tool_notice_of(provenance).or_else(|| crate::notice_read::read(text))
}

/// Condition key: sender, title sans counts.
fn notice_key(notice: &Value) -> Option<String> {
    let field = |k: &str| notice.get(k).and_then(Value::as_str);
    Some(crate::notice_read::condition_key(field("sender").unwrap_or_default(), field("title")?))
}

/// Whether a prompt's provenance is a notice's.
pub(crate) fn is_notice(provenance: Option<&Value>) -> bool {
    provenance.and_then(|p| p.get("kind")).and_then(Value::as_str) == Some(NOTICE_KIND)
}

/// `explicit` (`pr:N`/`topic:T`), else sender + PR named in line 1, else sender.
pub(crate) fn thread_key(explicit: Option<&str>, sender: &str, text: &str) -> String {
    if let Some(key) = explicit.filter(|k| !k.is_empty()) {
        return key.to_owned();
    }
    let prefix = if let Some(sender) = sender.strip_prefix("declared:") {
        format!("declared:{sender}")
    } else {
        let sender = sender
            .strip_prefix("session:")
            .or_else(|| sender.strip_prefix("raw:"))
            .unwrap_or(sender);
        format!("from:{sender}")
    };
    // Program notices thread per sender+kind (`inbox_fold.rs`).
    if let Some(key) = fold::notice_key(&prefix, text) {
        return key;
    }
    match first_pr(text.lines().next().unwrap_or_default()) {
        Some(n) => format!("{prefix}/pr:{n}"),
        None => prefix,
    }
}

/// `pr` (number or `#N`) or `topic`.
pub(crate) fn explicit_thread(mux: Option<&Value>) -> Result<Option<String>, RpcError> {
    let Some(mux) = mux else { return Ok(None) };
    let bad = |what: &str| {
        RpcError::invalid_params(what.to_owned())
            .with_data(json!({"reason": "thread.value_refused"}))
    };
    match mux.get("pr") {
        None | Some(Value::Null) => {}
        Some(Value::Number(n)) => match n.as_u64() {
            Some(n) if n > 0 => return Ok(Some(format!("pr:{n}"))),
            _ => return Err(bad("pr must be a pull request number")),
        },
        Some(Value::String(s)) => match s.trim_start_matches('#').parse::<u64>() {
            Ok(n) if n > 0 => return Ok(Some(format!("pr:{n}"))),
            _ => return Err(bad("pr must be a pull request number")),
        },
        Some(_) => return Err(bad("pr must be a pull request number")),
    }
    match mux.get("topic") {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(t)) => {
            let t = t.trim();
            if t.is_empty() || t.len() > 200 || t.contains('\n') {
                return Err(bad("topic must be one line of 1 to 200 bytes"));
            }
            // A thread id from `inbox_threads` names itself.
            if t.starts_with("pr:") || t.starts_with("topic:") || t.starts_with("from:") {
                return Ok(Some(t.to_owned()));
            }
            Ok(Some(format!("topic:{t}")))
        }
        Some(_) => Err(bad("topic must be a string")),
    }
}

/// The first pull request a line names: `#N`, or `pull/N` in a link.
fn first_pr(line: &str) -> Option<u64> {
    let digits = |s: &str| {
        let n: String = s.chars().take_while(char::is_ascii_digit).collect();
        n.parse::<u64>().ok().filter(|n| *n > 0)
    };
    let mut best: Option<(usize, u64)> = None;
    for marker in ["#", "pull/"] {
        for (i, _) in line.match_indices(marker) {
            if let Some(n) = line.get(i..).and_then(|s| s.strip_prefix(marker)).and_then(digits)
                && best.is_none_or(|(at, _)| i < at)
            {
                best = Some((i, n));
            }
        }
    }
    best.map(|(_, n)| n)
}

/// How a thread reads in a notice: `#N`, the topic, or "messages".
fn label(key: &str) -> String {
    if let Some(name) = key.strip_prefix("declared:") {
        if let Some((_, n)) = name.rsplit_once("/pr:") {
            return format!("#{n} (self-declared, unauthenticated)");
        }
        return format!("{name} (self-declared, unauthenticated)");
    }
    if let Some(n) = key.strip_prefix("pr:") {
        return format!("#{n}");
    }
    if let Some(t) = key.strip_prefix("topic:") {
        return format!("\"{t}\"");
    }
    match key.rsplit_once("/pr:") {
        Some((_, n)) => format!("#{n}"),
        None => "messages".to_owned(),
    }
}

/// Transcript label: [`label`] minus declared-sender words.
fn shown_label(key: &str) -> String {
    match key.strip_prefix("declared:") {
        Some(name) => match name.rsplit_once("/pr:") {
            Some((_, n)) => format!("#{n}"),
            None => "messages".to_owned(),
        },
        None => label(key),
    }
}

/// Whether a prompt's provenance marks it a chat's first work ([`FIRST_WORK`]).
pub(super) fn is_first_work(provenance: Option<&Value>) -> bool {
    provenance.and_then(|p| p.get(FIRST_WORK)).and_then(Value::as_bool) == Some(true)
}

/// Provenance's sender session, not a self-named one.
pub(super) fn sender_session(provenance: Option<&Value>) -> Option<String> {
    let from = provenance?.get("from")?.as_str()?;
    if from == crate::prompt_provenance::NAMED_SENDER || from.is_empty() {
        return None;
    }
    Some(from.strip_prefix("acp:").unwrap_or(from).to_owned())
}

/// `MACHINE/SESSION` (`prompt_provenance::FROM_RELAY`).
fn relayed_name(sender: &Value) -> Option<String> {
    let relay = sender.get("relay").filter(|r| r.is_object())?;
    let machine = relay.get("machine").and_then(Value::as_str).filter(|m| !m.is_empty())?;
    Some(match relay.get("session").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        Some(session) => format!("{machine}/{session}"),
        None => machine.to_owned(),
    })
}

/// Name only; verified is a mark (Leo, 2026-11-07:
/// "Why does it say it's self-declared if we can just detect the thing?").
fn shown_sender(sender: &Value, fallback: &str) -> String {
    if let Some(name) = relayed_name(sender) {
        return name;
    }
    let label = sender.get("label").and_then(Value::as_str).filter(|v| !v.is_empty());
    let declared = sender.get("labelDeclared").and_then(Value::as_bool) == Some(true);
    match label {
        Some(label) if declared && fallback.is_empty() => label.to_owned(),
        Some(label) if declared && sender.get("authenticated") != Some(&Value::Bool(true)) => {
            label.to_owned()
        }
        _ => fallback.to_owned(),
    }
}

/// Agent-text name (notice, `inbox_read`) marking self-declared; see [`shown_sender`].
fn display_sender(sender: &Value, fallback: &str) -> String {
    let shown = display_sender_name(sender, fallback);
    match subagent_label(sender) {
        Some(sub) => format!("{shown}'s {sub}"),
        None => shown,
    }
}

fn thread_sender(provenance: Option<&Value>, sender: &str) -> String {
    let identity = crate::prompt_provenance::sender_record(
        provenance,
        sender_session(provenance).as_deref(),
        None,
    );
    if identity.get("authenticated") == Some(&Value::Bool(false))
        && identity.get("labelDeclared") == Some(&Value::Bool(true))
        && let Some(label) = identity.get("label").and_then(Value::as_str)
    {
        return format!("declared:{label}");
    }
    // Key authenticated threads by display name (session id routes replies) so `from:<name>`
    // threads don't split.
    if identity.get("authenticated") == Some(&Value::Bool(true)) {
        if sender.starts_with("declared:")
            || sender.starts_with("session:")
            || sender.starts_with("raw:")
        {
            return format!("session:{sender}");
        }
        return sender.to_owned();
    }
    if sender.starts_with("declared:")
        || sender.starts_with("session:")
        || sender.starts_with("raw:")
    {
        format!("raw:{sender}")
    } else {
        sender.to_owned()
    }
}

/// Re-keys, in memory, a bare thread old provenance shows self-declared; log unchanged.
fn legacy_thread_key(provenance: Option<&Value>, from: &str, thread: String) -> String {
    let prefix = format!("from:{from}");
    let Some(suffix) = thread.strip_prefix(&prefix) else { return thread };
    let declared = thread_sender(provenance, from);
    declared.strip_prefix("declared:").map(|_| format!("{declared}{suffix}")).unwrap_or(thread)
}

/// Old `from:<label>` handles to re-keyed declared threads still read, unmerged with sessions.
fn thread_matches(item: &Item, requested: &str, allow_declared_fallback: bool) -> bool {
    item.thread == requested
        || (allow_declared_fallback
            && item
                .thread
                .strip_prefix("declared:")
                .is_some_and(|rest| requested == format!("from:{rest}")))
}

/// Reply thread on the peer inbox, keyed by display name to stay stable with session ids.
fn reply_thread_key(thread: &str, sender_name: &str) -> String {
    match thread.strip_prefix("from:") {
        Some(rest) => match rest.rsplit_once("/pr:") {
            Some((_, n)) => format!("from:{sender_name}/pr:{n}"),
            None => format!("from:{sender_name}"),
        },
        None => thread.to_owned(),
    }
}

/// Lane (`lane_reports.rs`) or task (`tasks.rs`) report.
fn is_report(provenance: Option<&Value>) -> bool {
    let kind = provenance.and_then(|p| p.get("kind")).and_then(Value::as_str);
    kind == Some(super::lane_reports::KIND) || kind == Some("task_result")
}

/// Wire kind: `blocker`, `action` or `fyi`.
fn kind_of(class: PromptClass) -> &'static str {
    match class {
        PromptClass::Block | PromptClass::Question => "blocker",
        PromptClass::Result => "action",
        PromptClass::Fyi => "fyi",
    }
}

/// Unclassified notices wait as FYIs.
fn default_notice_class(class: Option<PromptClass>) -> PromptClass {
    class.unwrap_or(PromptClass::Fyi)
}

/// First line, cut to [`PREVIEW_CHARS`], inside [`relay_body`].
fn preview(text: &str) -> String {
    let line = relay_body(text).lines().find(|l| !l.trim().is_empty()).unwrap_or_default().trim();
    let cut: String = line.chars().take(PREVIEW_CHARS).collect();
    if cut.len() < line.len() { format!("{cut}…") } else { cut }
}

/// The message inside the lane-gh broker's label (`[message N from VM/LANE (an agent, not Leo),
/// relayed by the lane-gh broker; its text ends at "[end of message N]"]`, the text, then
/// `[end of message N]`), else `text` as written. The agent still gets the label (it keeps a lane's
/// words from reading as Leo's); only what the transcript previews leaves it out. The web reads the
/// same form (webviews relayEnvelope.ts).
pub(crate) fn relay_body(text: &str) -> &str {
    let trimmed = text.trim();
    let Some((head, rest)) = trimmed.split_once('\n') else { return text };
    let head = head.trim_end();
    let Some(nonce) = head.strip_prefix("[message ").and_then(|h| h.split(' ').next()) else {
        return text;
    };
    let nonce_ok = (4..=64).contains(&nonce.len())
        && nonce.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-');
    let ends = format!("; its text ends at \"[end of message {nonce}]\"]");
    if !nonce_ok || !head.contains(" (an agent, not Leo), relayed by ") || !head.ends_with(&ends) {
        return text;
    }
    // Only a final own-line marker ends it.
    match rest.strip_suffix(format!("[end of message {nonce}]").as_str()) {
        Some(body) if body.is_empty() || body.ends_with('\n') => body.trim(),
        _ => text,
    }
}

/// The notice of `items`: one line per thread, blockers first, then newest. Within
/// [`WHOLE_BYTES`] every message is whole (a lone one-liner on its line, others quoted oldest
/// first); else each line previews the newest, naming `inbox_read` (or the shell).
/// Explaining the inbox is the tools' job (Leo, 2026-10-31:
/// "why is there so much additional text?").
///
/// The parts (provenance `threads`) are what the transcript draws: per thread id, label,
/// senders, new count, blocker, preview, sender session, whole messages when held;
/// else `newest` whole within [`NEWEST_BYTES`] and [`NEWEST_TOTAL_BYTES`]. The agent's text
/// keeps previews.
#[cfg(test)]
pub(super) fn render(items: &[&Item]) -> (String, Value) {
    render_read(items, &reader::Summaries::new())
}

/// [`render`] with `inbox_reader.rs` summaries by id: a non-blocker thread shows its newest's
/// summary for the preview and sorts by goal relevance, then newest.
pub(super) fn render_read(items: &[&Item], summaries: &reader::Summaries) -> (String, Value) {
    let mut threads: Vec<(&str, Vec<&Item>)> = Vec::new();
    for item in items {
        match threads.iter_mut().find(|(k, _)| *k == item.thread) {
            Some((_, list)) => list.push(item),
            None => threads.push((&item.thread, vec![item])),
        }
    }
    // A folded page repeat is no blocker.
    let blocker = |list: &[&Item]| list.iter().any(|i| i.class.urgent() && !folded(i));
    let newest = |list: &[&Item]| list.iter().map(|i| i.at).max().unwrap_or(0);
    let whole = items.iter().map(|i| i.text.len()).sum::<usize>() <= WHOLE_BYTES;
    let summary = |list: &[&Item]| {
        let last = list.iter().max_by_key(|i| i.at)?;
        summaries.get(&last.prompt_id).filter(|_| !whole && !blocker(list))
    };
    // Unread by the reader: in the middle, as background is not noise.
    let score = |list: &[&Item]| summary(list).map_or(1, |s| s.score);
    threads.sort_by_key(|(_, list)| {
        (!blocker(list), std::cmp::Reverse(score(list)), std::cmp::Reverse(newest(list)))
    });
    let n = threads.len();
    let mut text = format!(
        "[inbox] New messages from other agents in {n} thread{}.",
        if n == 1 { "" } else { "s" }
    );
    if !whole {
        text.push_str(
            " Read one whole with inbox_read (its thread id), or at a shell: \
             acpmux session inbox \"$ACPMUX_SESSION_ID\" --thread ID --mark-read",
        );
    }
    let mut parts = Vec::new();
    let mut newest_left = NEWEST_TOTAL_BYTES;
    for (key, list) in &threads {
        let last = list.iter().max_by_key(|i| i.at).copied();
        // Agent text marks declared; parts don't.
        let mut from: Vec<String> = Vec::new();
        let mut names: Vec<String> = Vec::new();
        for i in list {
            let shown = display_sender(&i.sender, &i.from);
            if !from.contains(&shown) {
                from.push(shown);
            }
            let name = shown_sender(&i.sender, &i.from);
            if !names.contains(&name) {
                names.push(name);
            }
        }
        let tag = if blocker(list) { "[blocker] " } else { "" };
        let head = format!("{tag}{} new in {} from {}", list.len(), label(key), from.join(", "));
        let one_line = match list.as_slice() {
            [only] if whole && !body(&only.text).is_empty() && !body(&only.text).contains('\n') => {
                Some(body(&only.text))
            }
            _ => None,
        };
        if let Some(line) = one_line {
            text.push_str(&format!("\n- {head}: {line} (thread {key})"));
        } else if whole {
            text.push_str(&format!("\n- {head} (thread {key}):"));
            for (at, item) in list.iter().enumerate() {
                if at > 0 {
                    text.push_str("\n  >");
                }
                // Several messages each name their sender first.
                let shown = display_sender(&item.sender, &item.from);
                let lead = if list.len() > 1 { format!("{shown}: ") } else { String::new() };
                // A message of no text still gets its quote line, so none goes missing.
                let mut lines: Vec<&str> = body(&item.text).lines().collect();
                if lines.is_empty() {
                    lines.push("");
                }
                for (row, line) in lines.into_iter().enumerate() {
                    let lead = if row == 0 { lead.as_str() } else { "" };
                    let quoted = format!("  > {lead}{line}");
                    text.push('\n');
                    text.push_str(quoted.trim_end());
                }
            }
        } else {
            let line = match summary(list) {
                // Marked, so the agent never takes the reader's words for the sender's.
                Some(s) => format!("(summary) {}", s.line),
                None => last.map(|i| preview(&i.text)).unwrap_or_default(),
            };
            text.push_str(&format!("\n- {head}: {line} (thread {key})"));
        }
        let ids: Vec<&str> = list.iter().map(|i| i.prompt_id.as_str()).collect();
        let mut part = json!({
            "threadId": key, "label": shown_label(key), "new": list.len(), "from": names,
            "promptIds": ids, "blocker": blocker(list),
            "preview": last.map(|i| preview(&i.text)), "newestAt": newest(list),
        });
        if let Some(last) = last.filter(|item| item.sender.is_object()) {
            part.set("sender", Value::clone(&last.sender));
        }
        if let Some(s) = summary(list) {
            part.set("summary", json!(s.line));
            part.set("relevance", json!(s.score));
        }
        if let Some(session) = last.and_then(|i| i.from_session.as_deref()) {
            part.set("fromSession", json!(session));
        }
        // Compact row (Leo, 2026-11-25: "how can we improve this?"): detector, severity,
        // title, "×3, last 09:40Z".
        if let Some((last, notice)) = last.and_then(|i| Some((i, i.tool_notice.as_ref()?))) {
            let key = notice_key(notice);
            let same: Vec<&&Item> = list
                .iter()
                .filter(|i| i.tool_notice.as_ref().and_then(notice_key) == key)
                .collect();
            let mut row = json!({
                "sender": notice.get("sender"), "severity": notice.get("severity"),
                "title": notice.get("title"), "repeats": same.len(),
                "lastAt": same.iter().map(|i| i.at).max().unwrap_or(last.at),
            });
            if let Some(host) = notice.get("host") {
                row.set("host", host.clone());
            }
            part.set("notice", row);
        }
        // So a folded thread never hides a fire.
        if let Some(severity) = loudest(list) {
            part.set("severity", json!(severity));
        }
        if whole {
            let messages: Vec<Value> = list
                .iter()
                .map(|i| {
                    let shown = shown_sender(&i.sender, &i.from);
                    let mut m =
                        json!({"promptId": i.prompt_id, "from": shown, "at": i.at, "text": i.text});
                    if i.sender.is_object() {
                        m.set("sender", Value::clone(&i.sender));
                    }
                    if let Some(notice) = &i.tool_notice {
                        m.set("notice", notice.clone());
                    }
                    m
                })
                .collect();
            part.set("messages", json!(messages));
        } else if let Some(last) = last.filter(|i| i.text.len() <= NEWEST_BYTES.min(newest_left)) {
            newest_left -= last.text.len();
            part.set("newest", json!(last.text));
        }
        parts.push(part);
    }
    (text, json!(parts))
}

/// Order: `prompt_provenance::NOTICE_SEVERITIES`.
fn loudest(items: &[&Item]) -> Option<&'static str> {
    let rank = |i: &&Item| {
        let severity = i.tool_notice.as_ref()?.get("severity")?.as_str()?;
        crate::prompt_provenance::NOTICE_SEVERITIES.iter().position(|s| *s == severity)
    };
    let top = items.iter().filter_map(rank).max()?;
    crate::prompt_provenance::NOTICE_SEVERITIES.get(top).copied()
}

impl Item {
    /// Idle-wake time (module docs, "Deadlines").
    pub(super) fn due(&self) -> u64 {
        if self.rides_along() { u64::MAX } else { self.expiry_due() }
    }
}

/// Drops blank edge lines; keeps the first line's indent (code blocks stay).
fn body(text: &str) -> &str {
    text.trim_start_matches(['\n', '\r']).trim_end()
}

/// Whether `item` may wake the idle chat of `meta`.
fn wakes(meta: &SessionMeta, item: &Item) -> bool {
    match item.verdict {
        Some(verdict) => verdict == page_rule::Verdict::Page,
        None => {
            item.fire
                || wakes_as(
                    meta,
                    item.class,
                    item.report,
                    item.waited,
                    item.from_session.as_deref(),
                )
        }
    }
}

/// `u64::MAX` if none. Folded page repeats (`inbox_page_rule.rs`) go with the next notice.
fn earliest_due(new: &[&Item]) -> u64 {
    new.iter().filter(|i| !folded(i)).map(|i| i.due()).min().unwrap_or(u64::MAX)
}

/// `ls` deadline row: new messages past deadline, and the soonest (module docs,
/// "Deadlines"). NOW counts sessions with `inboxOverdue` (`acpmux ls --live --fields`) red.
pub(super) fn deadline_row(session: &Session, meta: &SessionMeta) -> (usize, Option<u64>) {
    let now = now_ms();
    let lapsed = super::cold_wake::coldness(meta, now).is_some();
    deadline_counts(&session.inbox().items, now, |i| quiet(&session.id, meta, lapsed, i))
}

fn deadline_counts<'a>(
    items: impl IntoIterator<Item = &'a Item>,
    now: u64,
    is_quiet: impl Fn(&Item) -> bool,
) -> (usize, Option<u64>) {
    let mut overdue = 0;
    let mut due_at: Option<u64> = None;
    for item in items.into_iter().filter(|i| !i.noticed && !folded(i)) {
        let due = due_for(item, is_quiet(item));
        if due < now {
            overdue += 1;
        }
        due_at = Some(due_at.map_or(due, |d| d.min(due)));
    }
    (overdue, due_at)
}

/// Waits for the next turn: cache lapsed (`cold_wake.rs`) and [`reader::quiet`] says
/// background/noise; not a blocker, FIRE, page/fold, parent's/delegator's or waited
/// message. Deadline: [`due_for`].
fn quiet(session_id: &str, meta: &SessionMeta, lapsed: bool, item: &Item) -> bool {
    lapsed
        && !item.fire
        && !item.waited
        && !item.class.urgent()
        && item.verdict.is_none()
        && !controls(meta, item.from_session.as_deref())
        && reader::quiet(session_id, &item.prompt_id)
}

/// [`Item::due`]; an FYI's if [`quiet`].
fn due_for(item: &Item, is_quiet: bool) -> u64 {
    if is_quiet && !item.rides_along() {
        crate::prompt_class::due_at(PromptClass::Fyi, item.at, item.within)
    } else {
        item.due()
    }
}

fn folded(item: &Item) -> bool {
    item.verdict == Some(page_rule::Verdict::Fold)
}

fn fire_notice(notice: Option<&Value>) -> bool {
    notice.and_then(|n| n.get("severity")).and_then(Value::as_str) == Some("fire")
}

fn ordinary_fyi(item: &Item) -> bool {
    item.class == PromptClass::Fyi && !item.fire && item.verdict != Some(page_rule::Verdict::Page)
}

/// Pre-inbox [`wakes`]. `waited` (`prompt_provenance::waited`) wakes any class: an idle chat
/// never flushes what wakes nobody (#55196), so a message sent while the hub was down
/// would never run. A sender-named FYI is never `waited` (`inbox_admit::notice_waited`).
fn wakes_as(
    meta: &SessionMeta,
    class: PromptClass,
    report: bool,
    waited: bool,
    from: Option<&str>,
) -> bool {
    match class {
        PromptClass::Block | PromptClass::Question => true,
        PromptClass::Fyi => waited,
        PromptClass::Result => meta.turn_count == 0 || report || waited || controls(meta, from),
    }
}

/// A waking result may wait [`WARM_HOLD_MS`] for company, not the 2 s burst window, unless
/// it is the chat's first work, waited for this machine, or comes from the chat's starter or
/// delegator (the next step: goes at once).
fn holds_wake(meta: &SessionMeta, item: &Item) -> bool {
    item.class == PromptClass::Result
        && !item.fire
        && item.verdict.is_none()
        && !item.waited
        && meta.turn_count > 0
        && !controls(meta, item.from_session.as_deref())
}

/// Steers in at once, with every new message: a block, question, fire notice, or the
/// parent's/delegator's message. Other results wait [`STEER_COALESCE_MS`]; FYIs, the flush.
fn steers_at_once(meta: &SessionMeta, item: &Item) -> bool {
    match item.class {
        PromptClass::Block | PromptClass::Question => true,
        PromptClass::Fyi => item.fire,
        PromptClass::Result => controls(meta, item.from_session.as_deref()),
    }
}

/// `from` is the lineage parent or delegator: the work's next step.
fn controls(meta: &SessionMeta, from: Option<&str>) -> bool {
    let parent = meta.lineage.as_ref().map(|l| l.parent.as_str());
    from.is_some() && (from == parent || from == meta.delegator.as_deref())
}

/// It would sit until [`FLUSH_MS`]: nothing new wakes or is due and the chat is idle (or
/// in a turn taking no notice, not the person's), or only FYIs are new (`inbox_review`).
fn would_strand(session: &Session, inbox: &Inbox, meta: &SessionMeta, class: PromptClass) -> bool {
    // FYIs alone wait even past first work.
    if fyis_alone_wait(inbox, class) {
        return true;
    }
    if inbox.due_now || inbox.held_by_person || inbox.first.is_some() {
        return false;
    }
    if inbox.items.iter().any(|i| !i.noticed && wakes(meta, i)) {
        return false;
    }
    match session.turn() {
        None => true,
        Some(turn) => !turn.persons && !session.steering.load(Ordering::SeqCst),
    }
}

/// Only FYIs new, none due by a Stop (`inbox_review`): no first-work or continuation turn
/// brings them sooner.
fn fyis_alone_wait(inbox: &Inbox, class: PromptClass) -> bool {
    class == PromptClass::Fyi
        && !inbox.due_now
        && inbox.items.iter().filter(|i| !i.noticed).all(ordinary_fyi)
}

/// Inbox would hold it unwoken (`PromptOptions::wake_or_fail`): undelivered, exit 1, no
/// hang (round-2 eval waited 300 s).
pub(super) fn not_woken(receiver: &str, sender: &str, class: PromptClass) -> RpcError {
    let message = match class {
        PromptClass::Fyi => format!(
            "send.not_woken: an fyi from {sender} neither wakes {receiver} nor interrupts its \
             turn: it waits for its next notice (at the latest 60 minutes on, its deadline). \
             Nothing was delivered. Send it again with --class question to have it read now, or with \
             --no-wait to leave it in its inbox."
        ),
        _ => format!(
            "send.not_woken: {receiver} is idle, and a result or action from {sender} does not \
             wake it (only a question or blocker does, or a message from the session that started \
             it or first gave it work). Nothing was delivered. Send it again with --class question \
             to wake it, or with --no-wait to leave it in its inbox (delivered within 15 minutes)."
        ),
    };
    RpcError::new(-32000, message)
        .with_data(json!({"reason": "send.not_woken", "retryable": false, "receiver": receiver}))
}

/// A turn comes unprompted (waking message, own notice, first-work hold), so
/// `server/wait.rs` waits on (round-2 eval A4).
pub(super) fn turn_coming(session: &Session) -> bool {
    if session.turn().is_some() || session.stop_hold.load(Ordering::SeqCst) != 0 {
        return false;
    }
    let meta = session.meta();
    if meta.status == SessionStatus::Closed {
        return false;
    }
    let inbox = session.inbox();
    inbox.in_flight.is_some()
        || inbox.first.is_some()
        || ((inbox.held_by_person || inbox.due_now) && inbox.items.iter().any(|i| !i.noticed))
        || inbox.items.iter().any(|i| !i.noticed && wakes(&meta, i))
}

/// "general-purpose subagent a0a68e7a" (`prompt_provenance::FROM_SUBAGENT`).
fn subagent_label(sender: &Value) -> Option<String> {
    let sub = sender.get("subagent")?;
    let id = sub.get("id").and_then(Value::as_str)?;
    let kind = sub.get("type").and_then(Value::as_str).unwrap_or("subagent");
    Some(format!("{kind} subagent {}", id.chars().take(8).collect::<String>()))
}

/// A connected `PromptOptions::reply_reader` caller: only its request outlives delivery
/// (bench round 4, A5).
pub(super) fn reader_waits(item: &Item) -> bool {
    item.answer.as_ref().is_some_and(|tx| tx.receiver_count() > 0)
        && item.reader.as_ref().is_some_and(|ended| !*ended.borrow())
}

/// Reply returns to the asker at turn end (`question_replies.rs`): no caller waits.
pub(super) fn reply_goes_back(item: &Item) -> bool {
    asks_a_session(item) && !reader_waits(item)
}

/// Bound to a session asker (`Item::asker`).
fn asks_a_session(item: &Item) -> bool {
    matches!(item.class, PromptClass::Question | PromptClass::Block)
        && item.asker.is_some()
        && !item.from.is_empty()
        && !item.report
}

/// How senders get answers, or None: waiters and questions, this turn's reply; others,
/// `inbox_reply`/`acpmux send`; subagents, their send's reply. Without it (round-2 eval)
/// the receiver tried SendMessage.
fn reply_hint(items: &[&Item]) -> Option<String> {
    let mut waiting: Vec<String> = Vec::new();
    let mut sent_back: Vec<String> = Vec::new();
    let mut later: Vec<String> = Vec::new();
    let mut leads: Vec<String> = Vec::new();
    fn add(list: &mut Vec<String>, name: String) {
        if !list.contains(&name) {
            list.push(name);
        }
    }
    for item in items {
        let session = item.from_session.is_some() && !item.from.is_empty();
        let sub = subagent_label(&item.sender);
        let shown = || match &sub {
            Some(sub) => format!("{}'s {sub}", item.from),
            None => display_sender(&item.sender, &item.from),
        };
        if reader_waits(item) {
            add(&mut waiting, shown());
        } else if reply_goes_back(item) {
            add(&mut sent_back, shown());
        } else if session && sub.is_none() {
            add(&mut later, item.from.clone());
        }
        if session && sub.is_some() {
            add(&mut leads, item.from.clone());
        }
    }
    let mut parts = Vec::new();
    if !waiting.is_empty() {
        parts.push(format!(
            "Your reply to this turn goes back to {}, waiting for it.",
            waiting.join(", ")
        ));
    }
    if !sent_back.is_empty() {
        parts.push(format!(
            "End your turn with your answer: acpmux sends this turn's reply to {} when it ends; \
             do not send it yourself as well.",
            sent_back.join(", ")
        ));
    }
    for name in &later {
        parts.push(format!(
            "To answer {name}, inbox_reply or the send tool (to: \"{name}\"); `acpmux send \
             {name}` in a shell only without them."
        ));
    }
    for lead in &leads {
        parts.push(format!(
            "A subagent reads only the reply to its own send; the send tool (to: \"{lead}\") \
             reaches {lead} itself."
        ));
    }
    (!parts.is_empty()).then(|| {
        format!("Reply with acpmux, not your harness's own messaging: {}", parts.join(" "))
    })
}

/// A prompt waits, so no notice steers ahead of it; an `aside` one (`QueuedPrompt::aside`)
/// holds none back.
fn prompt_waits(session: &Session) -> bool {
    session.queue.lock().unwrap_or_else(|e| e.into_inner()).iter().any(|q| !q.aside())
}

/// A person's prompt waits: no agent steer goes in (`turns.rs`), so the turn can end.
/// Agents' waiting messages hold none.
pub(super) fn persons_prompt_waits(session: &Session) -> bool {
    let queue = session.queue.lock().unwrap_or_else(|e| e.into_inner());
    queue.iter().any(|q| !q.aside() && q.run.agent.is_none())
}

/// Incl. one a person's prompt passed, or a restart rebuilt without its hold.
fn first_work_waits(session: &Session) -> bool {
    let queue = session.queue.lock().unwrap_or_else(|e| e.into_inner());
    queue.iter().any(|q| !q.aside() && is_first_work(q.run.provenance.as_ref()))
}

/// The person's (module docs): no agent's message or acpmux prompt (notice, digest,
/// cap notice, retry, continuation, compaction).
pub(super) fn persons_prompt(agent: Option<&str>, provenance: Option<&Value>) -> bool {
    let kind = provenance.and_then(|p| p.get("kind")).and_then(Value::as_str);
    let auto_resume = matches!(
        kind,
        Some(
            "auto_resume"
                | super::idle::cache_compact::KIND
                | super::cold_wake::KIND
                | super::plan_first::GO_KIND
        )
    );
    agent.is_none()
        && !auto_resume
        && !is_notice(provenance)
        && !super::digest::inbox_digest::is_digest(provenance)
        && !super::turn_cap::is_notice(provenance)
        && !super::subagent_retry::is_retry(provenance)
        && !is_subagent_resume(provenance)
}

/// A stopped subagent's Resume (`subagent_resume.rs`), not the person's.
fn is_subagent_resume(provenance: Option<&Value>) -> bool {
    provenance.and_then(|p| p.get("kind")).and_then(Value::as_str)
        == Some(super::subagent_resume::PROVENANCE_KIND)
}

/// The person started it: no notice or agent steer goes in.
pub(super) fn persons_turn(session: &Session) -> bool {
    session.turn().is_some_and(|t| t.persons)
}

/// It goes in after the person's turn (module docs), as its own turn.
pub(super) fn persons_turn_steer_refused() -> RpcError {
    RpcError::invalid_params(
        "steer.unavailable: the person's own turn runs; another agent's message goes in after it, as a turn of its own, so send without steer-only to queue",
    )
    .with_data(json!({"reason": "steer.unavailable", "turnCap": false, "personsTurn": true}))
}

/// A prompt waits, a person's turn runs, or the turn is past its cap (`turns.rs` rechecks).
pub(super) fn notice_held(session: &Session) -> bool {
    let turn = session.turn();
    prompt_waits(session)
        || review_box(session)
        || turn.as_ref().is_some_and(|t| t.persons)
        || turn.is_some_and(|t| capped(&session.meta(), t.started_at, now_ms()))
}

/// Whether the session's running turn is past its cap.
fn capped(meta: &SessionMeta, started_at: u64, now: u64) -> bool {
    super::turn_cap::turn_cap_ms(meta).is_some_and(|cap| now.saturating_sub(started_at) >= cap)
}

/// What the inbox does now.
#[derive(Clone, Copy)]
enum Next {
    Nothing,
    /// A steer into the running turn.
    Steer,
    /// A turn of its own, now.
    Wake,
    /// A turn of its own at this time.
    WakeAt(u64),
}

impl Hub {
    /// Notice of new messages; answers their waiting `session/prompt`s.
    fn deliver_notice(self: &Arc<Self>, session: &Arc<Session>, steer: bool) {
        let notice_id = format!("{NOTICE_ID_PREFIX}{}", uuid::Uuid::now_v7());
        let (text, whole, parts, ids, reads) = {
            let mut inbox = session.inbox();
            if inbox.in_flight.is_some() {
                return;
            }
            if inbox.items.iter().all(|i| i.noticed) {
                return;
            }
            // Cached summaries only (`inbox_reader.rs`); `reads` (e.g. pre-restart) start after unlock.
            let (summaries, reads) = {
                let new: Vec<&Item> = inbox.items.iter().filter(|i| !i.noticed).collect();
                reader::lookup(&session.id, &new)
            };
            // The wake timer is done: this notice carries what it waited for.
            if let Some(timer) = inbox.timer.take() {
                timer.abort();
            }
            inbox.held_by_person = false;
            inbox.due_now = false;
            let new: Vec<&Item> = inbox.items.iter().filter(|i| !i.noticed).collect();
            let started = std::time::Instant::now();
            let (mut text, parts) = render_read(&new, &summaries);
            if !summaries.is_empty() {
                let us = u64::try_from(started.elapsed().as_micros()).unwrap_or(u64::MAX);
                tracing::debug!(session = %session.id, summaries = summaries.len(), us, "inbox notice rendered");
            }
            let mut whole = team_page::whole_notice(&new);
            if let Some(hint) = reply_hint(&new) {
                for notice in [&mut text, &mut whole] {
                    notice.push('\n');
                    notice.push_str(&hint);
                }
            }
            let ids: Vec<String> = new.iter().map(|i| i.prompt_id.clone()).collect();
            let mut waiters = Vec::new();
            for item in inbox.items.iter_mut().filter(|i| !i.noticed) {
                item.noticed = true;
                if let Some(answer) = item.answer.take() {
                    waiters.push((item.prompt_id.clone(), answer));
                }
            }
            // Turn answers unwaited asker (`question_replies.rs`).
            let due: Vec<_> = inbox
                .items
                .iter()
                .filter(|i| ids.contains(&i.prompt_id) && asks_a_session(i))
                .filter_map(|i| {
                    let sub = i.sender.get("subagent").filter(|s| s.is_object()).cloned();
                    let mut due = super::question_replies::ReplyDue::pending(
                        &notice_id,
                        i.asker.clone()?,
                        sub,
                    );
                    due.reader = i.reader.clone();
                    Some(due)
                })
                .collect();
            for d in due {
                super::question_replies::keep_due(&mut inbox, d);
            }
            inbox.in_flight = Some((notice_id.clone(), ids.clone()));
            let carry = Carry { notice: notice_id.clone(), ids: ids.clone(), steer, waiters };
            inbox.carrying.push(carry);
            (text, whole, parts, ids, reads)
        };
        self.inbox_read_jobs(session, reads);
        let provenance = json!({"kind": NOTICE_KIND, "noticeId": notice_id, "threads": parts});
        let opts = PromptOptions {
            prompt_id: Some(notice_id.clone()),
            provenance: Some(provenance),
            // Ended turn: messages stay new.
            steer_only: steer,
            ..PromptOptions::default()
        };
        let (hub, s) = (self.clone(), session.clone());
        tokio::spawn(async move {
            // Toolless: whole (`inbox_team_page.rs`).
            let text = if hub.notice_reader_has_tools(&s).await { text } else { whole };
            let blocks = vec![json!({"type": "text", "text": text})];
            let result = Box::pin(hub.run_prompt(&s, blocks, CLIENT, steer, opts)).await;
            // In once written (`inbox_prompt_written`), however it ended (even a Stop).
            hub.notice_done(&s, &notice_id, &ids, result);
        });
    }

    /// In: senders get its answer. Not in: messages new again; refusal backs off retry.
    fn notice_done(
        self: &Arc<Self>,
        session: &Arc<Session>,
        notice_id: &str,
        ids: &[String],
        result: super::queue::Answer,
    ) {
        let answered = {
            let mut inbox = session.inbox();
            if inbox.in_flight.as_ref().is_some_and(|(id, _)| id == notice_id) {
                inbox.in_flight = None;
            }
            let at = inbox.written.iter().position(|id| id == notice_id);
            let went_in = at.map(|i| inbox.written.remove(i)).is_some();
            let at = inbox.carrying.iter().position(|c| c.notice == notice_id);
            let carry = at.map(|i| inbox.carrying.remove(i));
            let waiters = carry.map(|c| c.waiters).unwrap_or_default();
            // As `inbox_accept` reads it; else `inbox_closed` answers senders.
            let closed = super::queue::closing(session);
            if went_in {
                inbox.refused_at = 0;
                inbox.refusals = 0;
                let answer =
                    Arc::new(if closed { Err(super::queue::closing_error()) } else { result });
                for item in inbox.items.iter_mut().filter(|i| ids.contains(&i.prompt_id)) {
                    item.answered = Some(answer.clone());
                }
                for (_, waiter) in waiters {
                    waiter.send_replace(Some(super::queue::Answer::clone(&answer)));
                }
                inbox.settled.notify_waiters();
                Some(Arc::unwrap_or_clone(answer))
            } else if super::steer_end::is_stopped_steer_refused(&result) {
                // Stop, not agent refusal: no backoff; next turn (`inbox_review`).
                inbox.due_now = true;
                for item in inbox.items.iter_mut().filter(|i| ids.contains(&i.prompt_id)) {
                    item.noticed = false;
                }
                for (id, waiter) in waiters {
                    match inbox.items.iter_mut().find(|i| i.prompt_id == id) {
                        Some(item) if !closed => item.answer = Some(waiter),
                        _ => {
                            waiter.send_replace(Some(Err(super::queue::closing_error())));
                        }
                    }
                }
                inbox.settled.notify_waiters();
                None
            } else {
                // Tried again after the backoff, or sooner when a turn starts or ends.
                inbox.refused_at = now_ms();
                inbox.refusals = inbox.refusals.saturating_add(1);
                for item in inbox.items.iter_mut().filter(|i| ids.contains(&i.prompt_id)) {
                    item.noticed = false;
                }
                // One waiter per message while carried (`inbox_accept`): back on its message.
                for (id, waiter) in waiters {
                    match inbox.items.iter_mut().find(|i| i.prompt_id == id) {
                        Some(item) if !closed => item.answer = Some(waiter),
                        _ => {
                            waiter.send_replace(Some(Err(super::queue::closing_error())));
                        }
                    }
                }
                inbox.settled.notify_waiters();
                None
            }
        };
        // Waiting again; a turn past its cap gets its notice (`turn_cap.rs`), unless FYIs only.
        if answered.is_none() && !ids.is_empty() && !super::queue::closing(session) {
            let fyis_only = {
                let inbox = session.inbox();
                let mut carried = inbox.items.iter().filter(|i| ids.contains(&i.prompt_id));
                carried.all(|i| i.class == PromptClass::Fyi)
            };
            if !fyis_only {
                self.turn_cap_recheck(session);
            }
        }
        // Its questions that reached no turn get no reply (`question_replies.rs`).
        self.question_replies_settled(session, notice_id, answered.is_some());
        if let Some(answer) = answered {
            let mut msg = json!({"noticePromptId": notice_id, "promptIds": ids});
            match answer {
                Ok(answer) => {
                    msg.set("answer", answer);
                }
                Err(error) => {
                    msg.set("error", json!(error));
                }
            }
            self.append(session, "mux", "inbox_answered", msg);
        }
        self.inbox_review(session);
    }

    /// An adopted notice turn ended (`hosts.rs` `recover_work`): log `inbox_answered` as
    /// `notice_done` does, so a resend reads it (`logged_inbox_answer`), not "interrupted".
    /// No-op for non-notice or answered turns.
    pub(super) fn recovered_notice_done(
        &self,
        session: &Arc<Session>,
        notice_id: &str,
        result: &super::queue::Answer,
    ) {
        // Every notice's prompt id has the prefix: another turn's end reads no log.
        if !notice_id.starts_with(NOTICE_ID_PREFIX) {
            return;
        }
        let (mut ids, mut answered) = (None::<Vec<String>>, false);
        let kinds = ["inbox_noticed", "inbox_answered"];
        let scanned = self.scan_for_rebuild(session, &kinds, &mut |e: EventRecord| {
            if e.dir == "mux"
                && e.msg.get("noticePromptId").and_then(Value::as_str) == Some(notice_id)
            {
                if e.kind == "inbox_answered" {
                    answered = true;
                } else {
                    let carried = e.msg.get("promptIds").and_then(Value::as_array);
                    let carried = carried.into_iter().flatten().filter_map(Value::as_str);
                    ids = Some(carried.map(str::to_owned).collect());
                }
            }
            true
        });
        let Some(ids) = ids.filter(|ids| scanned.is_ok() && !answered && !ids.is_empty()) else {
            return;
        };
        let answer = Arc::new(if super::queue::closing(session) {
            Err(super::queue::closing_error())
        } else {
            result.clone()
        });
        {
            let mut inbox = session.inbox();
            for item in inbox.items.iter_mut().filter(|i| ids.contains(&i.prompt_id)) {
                item.answered = Some(answer.clone());
            }
            inbox.settled.notify_waiters();
        }
        let mut msg = json!({"noticePromptId": notice_id, "promptIds": ids});
        match Arc::unwrap_or_clone(answer) {
            Ok(answer) => {
                msg.set("answer", answer);
            }
            Err(error) => {
                msg.set("error", json!(error));
            }
        }
        self.append(session, "mux", "inbox_answered", msg);
    }

    /// Clears refusal backoff and the wake timer.
    pub(super) fn inbox_turn_started(self: &Arc<Self>, session: &Arc<Session>) {
        self.disarm_inbox(session);
        self.cold_batch_turn_started(session);
        let persons = persons_turn(session);
        let mut inbox = session.inbox();
        inbox.refused_at = 0;
        // Due at the person's turn end; a refused in-flight notice returns new.
        if persons && inbox.items.iter().any(|i| !i.noticed) {
            inbox.held_by_person = true;
        }
    }

    /// Prompt written (`run_prompt_joined`/`steer_turn`): its notice went in; messages noticed.
    pub(super) fn inbox_prompt_written(self: &Arc<Self>, session: &Arc<Session>, prompt_id: &str) {
        let landed = {
            let mut inbox = session.inbox();
            // Own turn: next may steer now; a steer waits for `notice_done`.
            let steer = inbox.carrying.iter().any(|c| c.notice == prompt_id && c.steer);
            let landed = match &inbox.in_flight {
                Some((id, _)) if id == prompt_id && steer => inbox.in_flight.clone(),
                Some((id, _)) if id == prompt_id => inbox.in_flight.take(),
                _ => None,
            };
            if let Some((id, ids)) = &landed {
                inbox.refusals = 0;
                inbox.written.push(id.clone());
                for item in inbox.items.iter_mut().filter(|i| ids.contains(&i.prompt_id)) {
                    item.notice = Some(id.clone());
                }
                inbox.settled.notify_waiters();
            }
            landed
        };
        if let Some((id, ids)) = landed {
            let msg = json!({"noticePromptId": id, "promptIds": ids});
            self.append(session, "mux", "inbox_noticed", msg);
        }
        self.inbox_review(session);
    }

    /// Stop took steer `notice_id` back unread (`steer_end.rs` `steer_turn`): log
    /// `inbox_returned` so a restart sees them new; `notice_done` renews them.
    pub(super) fn inbox_notice_unwritten(&self, session: &Arc<Session>, notice_id: &str) {
        let ids: Vec<String> = {
            let mut inbox = session.inbox();
            let Some(at) = inbox.written.iter().position(|id| id == notice_id) else { return };
            inbox.written.remove(at);
            let mut ids = Vec::new();
            for item in inbox.items.iter_mut().filter(|i| i.notice.as_deref() == Some(notice_id)) {
                item.notice = None;
                ids.push(item.prompt_id.clone());
            }
            ids
        };
        let msg = json!({"noticePromptId": notice_id, "promptIds": ids, "reason": "stopped"});
        self.append(session, "mux", "inbox_returned", msg);
    }

    /// Turn ended (`finish_turn`, `fail_unstarted_turn`): clears backoff; `started`: agent got
    /// its prompt.
    pub(super) fn inbox_turn_ended(
        self: &Arc<Self>,
        session: &Arc<Session>,
        turn_id: &str,
        turn: u64,
        started: bool,
    ) {
        // Not when its agent never got its prompt (`refused_retry_at`).
        if started {
            session.inbox().refused_at = 0;
        }
        self.question_replies_turn_ended(session, turn_id, turn, started);
        self.inbox_review(session);
    }

    /// A closed chat's inbox: its timer stops and its waiting senders are answered.
    pub(super) fn inbox_closed(&self, session: &Session) {
        self.disarm_inbox(session);
        let mut inbox = session.inbox();
        let carried = inbox.carrying.iter_mut().flat_map(|c| c.waiters.drain(..).map(|(_, w)| w));
        let waiting: Vec<Waiter> = carried.collect();
        let held = inbox.items.iter_mut().filter_map(|i| i.answer.take());
        for answer in waiting.into_iter().chain(held.collect::<Vec<_>>()) {
            answer.send_replace(Some(Err(super::queue::closing_error())));
        }
        inbox.settled.notify_waiters();
    }

    /// Re-arms the wake timer for `at` (lock held). A pending continuation defers wakes
    /// (`inbox_review`): recheck on release (`auto_resume.rs` `Pending`).
    fn arm_locked(
        self: &Arc<Self>,
        inbox: &mut Inbox,
        session: &Arc<Session>,
        at: u64,
        now: u64,
        mut released: tokio::sync::watch::Receiver<u64>,
    ) {
        let hub = Arc::downgrade(self);
        let weak: Weak<Session> = Arc::downgrade(session);
        let task = tokio::spawn(async move {
            let wait = std::time::Duration::from_millis(at.saturating_sub(now));
            tokio::select! {
                () = tokio::time::sleep(wait) => {}
                Ok(()) = released.changed() => {}
            }
            let (Some(hub), Some(session)) = (hub.upgrade(), weak.upgrade()) else { return };
            hub.inbox_review(&session);
        });
        if let Some(previous) = inbox.timer.replace(task.abort_handle()) {
            previous.abort();
        }
    }

    /// Aborts the wake timer, if one waits.
    fn disarm_inbox(&self, session: &Session) {
        let timer = session.inbox().timer.take();
        if let Some(timer) = timer {
            timer.abort();
        }
    }

    /// `_acpmux/inbox_reply`: `text` to the thread's newest sender.
    pub async fn inbox_reply(
        self: &Arc<Self>,
        session: &Arc<Session>,
        thread: &str,
        text: &str,
    ) -> Result<Value, RpcError> {
        let to = {
            let inbox = session.inbox();
            let allow_declared_fallback = thread.starts_with("from:")
                && !inbox.items.iter().any(|item| item.thread == thread);
            let newest = inbox
                .items
                .iter()
                .rev()
                .filter(|i| thread_matches(i, thread, allow_declared_fallback));
            newest.filter_map(|i| i.from_session.clone()).next()
        };
        let Some(to) = to else {
            return Err(RpcError::invalid_params(
                "inbox.no_sender: no message in that thread names a session here to answer",
            )
            .with_data(json!({"reason": "inbox.no_sender"})));
        };
        let target = self.resolve(&to)?;
        let name = session.read_meta(|m| m.name.clone());
        let prompt_id = uuid::Uuid::now_v7().to_string();
        let provenance = crate::prompt_provenance::session_message(&session.id, &name, &target.id);
        // A thread named by its sender's key here is named by ours there.
        let key = reply_thread_key(thread, &name);
        let (tx, rx) = tokio::sync::oneshot::channel();
        let opts = PromptOptions {
            prompt_id: Some(prompt_id.clone()),
            provenance: Some(provenance),
            agent: Some(name),
            thread: Some(key.clone()),
            inbox: true,
            on_accepted: Some(Box::new(move |v| {
                let _ = tx.send(v);
            })),
            ..PromptOptions::default()
        };
        let (hub, t) = (self.clone(), target.clone());
        let blocks = vec![json!({"type": "text", "text": text})];
        tokio::spawn(async move { hub.prompt_with(&t, blocks, "acpmux-inbox", true, opts).await });
        let accepted = rx.await.map_err(|_| RpcError::internal("the reply was refused"))?;
        Ok(
            json!({"sessionId": target.id, "promptId": prompt_id, "threadId": key, "accepted": accepted}),
        )
    }
}

/// Answer when the daemon died mid-notice.
fn interrupted(prompt_id: &str) -> Value {
    json!({
        "stopReason": Value::Null,
        "_meta": {"acpmux": {"promptId": prompt_id, "inbox": true, "duplicate": true, "status": "interrupted"}},
    })
}

/// An `inbox_answered` record's notice and answer.
fn answered_record(msg: &Value) -> Option<(String, super::queue::Answer)> {
    let notice = msg.get("noticePromptId").and_then(Value::as_str)?.to_owned();
    if let Some(answer) = msg.get("answer") {
        return Some((notice, Ok(answer.clone())));
    }
    let error = serde_json::from_value::<RpcError>(msg.get("error")?.clone()).ok()?;
    Some((notice, Err(error)))
}

/// Oldest read go past [`KEEP`]/[`KEEP_BYTES`].
fn trim(inbox: &mut Inbox) {
    let weight = |i: &Item| i.text.len();
    let mut bytes = inbox.items.iter().map(weight).sum::<usize>();
    if inbox.items.len() <= KEEP && bytes <= KEEP_BYTES {
        return;
    }
    // In-flight may go new again: kept.
    let carried: std::collections::HashSet<String> = inbox
        .in_flight
        .iter()
        .map(|(_, ids)| ids)
        .chain(inbox.carrying.iter().map(|c| &c.ids))
        .flat_map(|ids| ids.iter().cloned())
        .collect();
    let gone = |i: &Item| {
        i.surge_held
            || (i.read && i.noticed && i.answered.is_some() && !carried.contains(&i.prompt_id))
    };
    // One pass; `Vec::remove` was quadratic.
    let mut excess = inbox.items.len().saturating_sub(KEEP);
    let items = std::mem::take(&mut inbox.items);
    let mut kept = Vec::with_capacity(items.len());
    for item in items {
        if (excess > 0 || bytes > KEEP_BYTES) && gone(&item) {
            excess = excess.saturating_sub(1);
            bytes = bytes.saturating_sub(weight(&item));
            // The archive reader and resend ledger still resolve an evicted held post.
            if item.surge_held {
                inbox.archive_pending.push(fold::archive_line(&item));
                inbox.held_evicted.insert(item.thread);
            } else {
                inbox.trimmed.insert(item.prompt_id);
            }
        } else {
            kept.push(item);
        }
    }
    inbox.items = kept;
}

#[path = "inbox_team_page.rs"]
mod team_page;

#[cfg(test)]
#[path = "inbox_tests.rs"]
mod tests;

/// For `Hub::logged_inbox_answer`; all in `store` `KEYED_KINDS` (a test checks).
pub(crate) const INBOX_ANSWER_KINDS: &[&str] =
    &["inbox", "inbox_noticed", "inbox_answered", "inbox_removed"];
