//! On a cmux Cloud machine, this daemon's chats at work count as the machine's activity, so the
//! Cloud never pauses a machine for idleness while one of its chats runs a turn.
//!
//! The machine's Cloud agent (cmux-host `cloud/session.rs`) sends the machine's activity report
//! (`cloud.vm.status.report`), and the Cloud pauses a machine whose report shows no open session
//! and no recent input or agent action. The terminal daemon's count (`subscribe-activity`) sees
//! attached terminals and hook-reported agents, never an ACP chat's turn, so a Cloud chat mid-turn
//! with no app attached looked idle.
//!
//! So this daemon tells the agent, as one `{"acp_activity": {"turns": n,
//! "last_agent_action_at": ms}}` line per connection on its socket, how many of its own sessions
//! are at work ([`crate::hub::Hub::sessions_at_work`]: a turn running, queued, awaiting a
//! permission or question, a continuation pending, a background task, subagent or sub-session at
//! work) and when its agents last acted (a turn's start or end, a tool call, a permission
//! request). A line goes when the count changes, when an agent acted with none at work (a turn's
//! `turn_result` read after its end already counted 0), and every [`RENEW`] in any case. The
//! agent forgets the count 90 s after the last line, so a daemon that died mid-turn does not keep
//! the machine awake forever, and it advertises `activity-turns` (the Cloud's go-ahead for a
//! short idle pause) only while these lines arrive, so an agent that restarted never reports 0
//! sessions as known before acpmux told it. A tool call between lines reaches the agent with the
//! next line; while a session is at work the machine is not idle anyway.
//!
//! Three rules keep a turn from looking idle (cmux#33328, #33329, #33330):
//! - Until this daemon's startup settles ([`crate::hub::Hub::startup_settled`]: the store and
//!   chat logs loaded, adoption done), it reports at least one session at work: a turn in an
//!   agent host that outlived the last daemon, or a cut turn about to resume, is not counted yet.
//! - The line that first says 0 at work after a count above 0 (or after startup) carries the
//!   time it was observed as the last action, so a quiet turn that just ended never reports an
//!   old tool call's time before its `turn_result` is read.
//! - Each line names its daemon (`"daemon"`: its socket path), so the agent keeps one count per
//!   daemon on the machine and adds them instead of letting an idle daemon's renewal replace a
//!   busy one's.
//!
//! Each line also carries `last_person_prompt_at` (Unix ms) once a person prompted one of this
//! daemon's chats ([`crate::hub::Hub::last_person_prompt_at`]: never an agent's message, a
//! trigger's delivery or a send from inside a session). The Cloud keeps the machine running for a
//! while after a person's chat (cmux-platform `IdlePolicy.ts`, the post-chat warm window; off with
//! `CLOUD_POST_CHAT_WARM_SECONDS=0`), and a chat's prompt is the only input of the person's a
//! Cloud chat makes. A new prompt time goes at once. It never moves backwards, and like the rest
//! of this report it lives in memory only.
//!
//! Each line also says what every session at work waits on (`"phases"`, capability
//! `activity-phases`), so the Cloud can tell a turn that only waits on the model from one that
//! runs a tool in the guest (cmux#34298):
//! `{"relayed": false, "turns": [{"phase", "since", "processes", "attached"}]}`, one entry per
//! session at work, in the order of their ids.
//! - `phase`: `tool` while one of its ACP tool calls is open (`tool_call` / `tool_call_update`
//!   at `in_progress`, until `completed` or `failed`); else `tool-starting` while a call is named
//!   but its input still streams (`crate::hub::tool_start`: Claude's block started, so a tool
//!   will run within seconds: the early wake; the Cloud reads any phase but `model-wait` as
//!   awake, so a sleep never starts under it and a resume can start before the call lands);
//!   A session whose every open call is a parked wait (`crate::parked_wait`: a `sleep` handed
//!   to the platform under the aggressive pause policy) is `parked` instead, with
//!   `"wake": [{"kind": "timer", "at": ms}]`, one per parked call: no local work runs, so the
//!   platform may pause the machine and wake it at the earliest `at` (RFD 0063 step 2). Today's
//!   Cloud reads `parked` as awake, like any phase but `model-wait`;
//!   else `pinned` while processes the agent left running (a
//!   background shell or task) or a background subagent or sub-session work; else `timer` while
//!   no turn runs and a timer its agent set has not fired (`hub/agent_timer.rs`: a /loop's wakeup
//!   or cron, with `wake_at`, its next due time in Unix ms, where known); else `pinned` while it
//!   is at work with no turn; else `person` while a permission or question waits; else
//!   `model-wait`.
//! - `since`: when this daemon first saw it in that phase (Unix ms).
//! - `processes`: how many processes it left running; `attached`: an attached client shows it.
//! - `relayed`: whether every turn's model stream ends outside this machine. No relay exists
//!   yet, so it is false and the Cloud never sleeps a machine inside a turn on it.
//!
//! A tool call a lagged event stream missed is forgotten at the turn's end or when the session
//! stops being at work, so a missed `completed` never holds `tool` past its turn. A missed start
//! is worse (a tool would run under `model-wait`), so after a lag every session then at work
//! reports `unknown` (which the Cloud reads as awake) until its turn ends or it is no longer at
//! work. A restarted daemon missed every event before its start the same way (a tool an agent
//! host that outlived the last daemon still runs), so every session at work until its startup
//! settles, and at the first look after, is `unknown` too ([`Tracker::startup`]): a pause never
//! lands under a tool this daemon did not see start (wake kind 5, cmuxterm-hq RFD 0017).
//!
//! Each line also carries `"turn_end": 1` (version [`TURN_END_VERSION`], capability
//! `activity-turn-end`): this daemon's promise that `turns` 0 means nothing is pending. No turn
//! runs or is queued, no permission or question waits, no continuation is pending, and no
//! background task, process, subagent or sub-session is at work (the count is
//! [`crate::hub::Hub::sessions_at_work`], which covers each). So a pause right when the count
//! drops to 0 loses nothing, and the Cloud may pause at turn end instead of after its 60 s
//! window, on the machines whose pause policy asks for it (cmux-platform `turn_end`). A daemon
//! older than this field sends no `turn_end`, and the agent then advertises no capability, so
//! the Cloud keeps its usual window.
//!
//! A machine without the agent's socket (every machine that is not a Cloud machine) sends nothing.

use crate::hub::{Hub, SessionAtWork};
use cmux_json::JsonSet as _;
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::AsyncWriteExt;

/// How often a line goes in any case. The agent keeps a count for 90 s
/// (cmux-host `cloud/wire.rs` `ACP_ACTIVITY_TTL_MS`), so two lines can be lost before it forgets.
pub(super) const RENEW: Duration = Duration::from_secs(20);
/// The `turn_end` field's version: 1 promises that a count of 0 means nothing pending (module doc).
pub(super) const TURN_END_VERSION: u64 = 1;
/// A line must not hold this loop on a dead socket.
const SEND_TIMEOUT: Duration = Duration::from_secs(2);

/// What was sent and what is known, sans I/O.
#[derive(Debug, Default)]
pub(super) struct Tracker {
    /// This daemon's name on the machine (its socket path); empty names none.
    daemon: String,
    /// The count and the action time the agent last got, if a line went.
    sent: Option<(u64, Option<u64>)>,
    /// The count last observed, sent or not.
    observed: Option<u64>,
    /// When this daemon's agents last acted (Unix ms).
    last_action: Option<u64>,
    /// When a person last prompted one of this daemon's chats (Unix ms).
    person_prompt: Option<u64>,
    /// The person's prompt time the agent last got.
    sent_person_prompt: Option<u64>,
    /// Each session's open tool calls (`in_progress`, not yet `completed` or `failed`).
    open_tools: BTreeMap<String, BTreeSet<String>>,
    /// Each session's calls named before they run ([`crate::hub::tool_start`]).
    starting: BTreeMap<String, BTreeSet<String>>,
    /// The event stream lagged: tool events may be missing. Sessions at work at the next read
    /// are `unknown` until their turn ends ([`Self::uncertain`]).
    lagged: bool,
    /// Sessions whose tool events may be missing since a lag.
    uncertain: BTreeSet<String>,
    /// This daemon started after events it never saw (every daemon's own tracker,
    /// [`Tracker::new`]): until its startup settles, each look is a lag ([`Self::startup`]).
    restarted: bool,
    /// Each session at work's phase and since when, once [`Self::observe`] ran.
    phases: Option<BTreeMap<String, TurnPhase>>,
    /// Each session's calls handed to the platform ([`Self::set_parked`]).
    parked: crate::parked_wait::ParkedMap,
    /// The phases the agent last got, by session: (phase, since).
    sent_phases: Option<Vec<PhaseKey>>,
}

/// A session's phase as the agent got it: by session id, phase, since, a `parked` session's
/// wakes and a `timer` phase's due time.
type PhaseKey = (String, &'static str, u64, Vec<crate::parked_wait::Wake>, Option<u64>);

/// What one session at work waits on (the module doc's `phases`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct TurnPhase {
    pub phase: &'static str,
    pub since: u64,
    pub processes: usize,
    pub attached: bool,
    /// A `parked` session's wakes, one per parked call.
    pub wake: Vec<crate::parked_wait::Wake>,
    /// A `timer` phase's next due time (Unix ms), where known.
    pub wake_at: Option<u64>,
}

impl Tracker {
    pub(super) fn new(daemon: String) -> Tracker {
        Tracker { daemon, restarted: true, ..Tracker::default() }
    }

    /// An agent acted at `at_ms` (a record's own time).
    pub(super) fn acted(&mut self, at_ms: u64) {
        if at_ms > 0 {
            self.last_action = Some(self.last_action.map_or(at_ms, |t| t.max(at_ms)));
        }
    }

    /// A person prompted one of this daemon's chats at `at_ms`; an older time changes nothing.
    pub(super) fn person_prompted(&mut self, at_ms: u64) {
        if at_ms > 0 {
            self.person_prompt = Some(self.person_prompt.map_or(at_ms, |t| t.max(at_ms)));
        }
    }

    /// Whether the record `dir`/`kind` is an agent action: a turn's start or end, a permission
    /// request, a tool call starting or changing.
    pub(super) fn is_action(dir: &str, kind: &str) -> bool {
        match dir {
            "mux" => matches!(kind, "turn_started" | "turn_result" | "permission_request"),
            "in" => matches!(kind, "tool_call" | "tool_call_update"),
            _ => false,
        }
    }

    /// An ACP record `kind` of session `sid` (`tool_call` or `tool_call_update`, `msg` its raw
    /// JSON-RPC message): opens or closes a tool call. True when the session's phase may have
    /// changed (its first call opened or its last closed).
    pub(super) fn tool_event(&mut self, sid: &str, kind: &str, msg: &Value) -> bool {
        if !matches!(kind, "tool_call" | "tool_call_update") {
            return false;
        }
        let update = msg.pointer("/params/update").unwrap_or(msg);
        let Some(id) = update.get("toolCallId").and_then(Value::as_str) else { return false };
        let status = update.get("status").and_then(Value::as_str);
        let before = (self.open_tools.contains_key(sid), self.starting.contains_key(sid));
        match status {
            // Named, its input still streaming (an update keeps whatever state it had).
            None | Some("pending") if kind == "tool_call" => {
                insert(&mut self.starting, sid, id);
            }
            Some("in_progress") => {
                remove(&mut self.starting, sid, id);
                insert(&mut self.open_tools, sid, id);
            }
            Some("completed" | "failed") => {
                remove(&mut self.starting, sid, id);
                remove(&mut self.open_tools, sid, id);
            }
            _ => return false,
        }
        before != (self.open_tools.contains_key(sid), self.starting.contains_key(sid))
    }

    /// Session `sid`'s turn ended: whatever call it left open (cancelled, or a `completed` the
    /// event stream dropped) is closed. True when one was open.
    pub(super) fn turn_ended(&mut self, sid: &str) -> bool {
        let uncertain = self.uncertain.remove(sid);
        let starting = self.starting.remove(sid).is_some();
        self.open_tools.remove(sid).is_some() || starting || uncertain
    }

    /// The event stream dropped events: what a session at work waits on is not known until its
    /// turn ends.
    pub(super) fn lagged(&mut self) {
        self.lagged = true;
    }

    /// Before each look ([`Self::observe`]): whether this daemon's startup has settled
    /// ([`crate::hub::Hub::startup_settled`]). A daemon that just started missed every tool
    /// event before it (an agent host that outlived the last daemon may run a tool now), so
    /// until it settles, and at the first look after (adoption's sessions show up then), every
    /// session at work is `unknown` until its turn ends, as after a lag.
    pub(super) fn startup(&mut self, settled: bool) {
        if self.restarted {
            self.lagged = true;
            self.restarted = !settled;
        }
    }

    /// Before each look: the calls each session handed to the platform (`Hub::parked`).
    pub(super) fn set_parked(&mut self, parked: crate::parked_wait::ParkedMap) {
        self.parked = parked;
    }

    /// The wakes of session `sid` when every call it has open is parked and none is starting,
    /// else None.
    fn parked_wakes(&self, sid: &str) -> Option<Vec<crate::parked_wait::Wake>> {
        let open = self.open_tools.get(sid)?;
        if self.starting.contains_key(sid) {
            return None;
        }
        let parked = self.parked.get(sid)?;
        open.iter().map(|call| parked.get(call).cloned()).collect()
    }

    /// The sessions at work as read at `now_ms`: each one's phase, its since kept while the
    /// phase holds. A session no longer at work forgets its open calls.
    pub(super) fn observe(&mut self, at_work: &[SessionAtWork], now_ms: u64) {
        let ids: BTreeSet<&str> = at_work.iter().map(|s| s.id.as_str()).collect();
        self.open_tools.retain(|sid, _| ids.contains(sid.as_str()));
        self.starting.retain(|sid, _| ids.contains(sid.as_str()));
        self.uncertain.retain(|sid| ids.contains(sid.as_str()));
        if std::mem::take(&mut self.lagged) {
            self.uncertain.extend(ids.iter().map(|id| (*id).to_owned()));
        }
        let before = self.phases.take().unwrap_or_default();
        let mut phases = BTreeMap::new();
        for s in at_work {
            let mut wake = Vec::new();
            let phase = if self.uncertain.contains(&s.id) {
                "unknown"
            } else if let Some(wakes) = self.parked_wakes(&s.id) {
                // A parked wait is not local work, but a process or subagent of its own is.
                if s.processes > 0 || s.below {
                    "pinned"
                } else {
                    wake = wakes;
                    "parked"
                }
            } else if self.open_tools.contains_key(&s.id) {
                "tool"
            } else if self.starting.contains_key(&s.id) {
                "tool-starting"
            } else if s.processes > 0 || s.below {
                "pinned"
            } else if !s.turn && s.timer.is_some() {
                "timer"
            } else if !s.turn {
                "pinned"
            } else if s.person {
                "person"
            } else {
                "model-wait"
            };
            let since = before.get(&s.id).filter(|p| p.phase == phase).map_or(now_ms, |p| p.since);
            let wake_at = s.timer.and_then(|t| t.wake_at).filter(|_| phase == "timer");
            let entry = TurnPhase {
                phase,
                since,
                processes: s.processes,
                attached: s.shown,
                wake,
                wake_at,
            };
            phases.insert(s.id.clone(), entry);
        }
        self.phases = Some(phases);
    }

    /// The phases as the agent gets them: by session id, phase, since and wake times.
    fn phase_key(&self) -> Option<Vec<PhaseKey>> {
        let phases = self.phases.as_ref()?;
        Some(
            phases
                .iter()
                .map(|(id, p)| (id.clone(), p.phase, p.since, p.wake.clone(), p.wake_at))
                .collect(),
        )
    }

    /// The line to send with `turns` sessions at work observed at `now_ms`, or None: on a
    /// renewal (`renew`), when the count changed, and with none at work when an agent acted since
    /// the last line. The first 0 after a count above 0 (or after none) counts as an action at
    /// `now_ms`: the work ended no earlier than it was seen to.
    pub(super) fn line(&mut self, turns: u64, renew: bool, now_ms: u64) -> Option<Value> {
        if turns == 0 && self.observed != Some(0) {
            self.acted(now_ms);
        }
        self.observed = Some(turns);
        let changed = match self.sent {
            None => true,
            Some((sent, _)) if sent != turns => true,
            Some((_, at)) => turns == 0 && at != self.last_action,
        };
        // Every phase change goes at once (the Cloud reads the last report on a timer).
        let phases = self.phase_key();
        let phases_changed = phases.is_some() && phases != self.sent_phases;
        // A person's prompt goes at once: it opens the Cloud's post-chat warm window.
        let prompted = self.person_prompt != self.sent_person_prompt;
        if !(changed || phases_changed || prompted || renew) {
            return None;
        }
        self.sent = Some((turns, self.last_action));
        self.sent_phases = phases;
        self.sent_person_prompt = self.person_prompt;
        let mut activity = json!({"turns": turns, "turn_end": TURN_END_VERSION});
        if let Some(at) = self.last_action {
            activity.set("last_agent_action_at", json!(at));
        }
        if let Some(at) = self.person_prompt {
            activity.set("last_person_prompt_at", json!(at));
        }
        if !self.daemon.is_empty() {
            activity.set("daemon", json!(self.daemon));
        }
        if let Some(phases) = &self.phases {
            let turns: Vec<Value> = phases
                .values()
                .map(|p| {
                    let mut turn = json!({"phase": p.phase, "since": p.since,
                        "processes": p.processes, "attached": p.attached});
                    if !p.wake.is_empty() {
                        let wake: Vec<Value> = p.wake.iter().map(|w| w.to_json()).collect();
                        turn.set("wake", json!(wake));
                    }
                    if let Some(at) = p.wake_at {
                        turn.set("wake_at", json!(at));
                    }
                    turn
                })
                .collect();
            activity.set("phases", json!({"relayed": false, "turns": turns}));
        }
        Some(json!({"acp_activity": activity}))
    }

    /// The agent did not take the last line: send the count again with the next chance.
    pub(super) fn unsent(&mut self) {
        self.sent = None;
        self.sent_phases = None;
        self.sent_person_prompt = None;
    }

    /// Whether the last successfully delivered line reported 0 sessions at work.
    pub(super) fn is_sent_idle(&self) -> bool {
        matches!(self.sent, Some((0, _)))
    }
}

/// Whether the periodic [`RENEW`] timer should stay armed after an activity check.
///
/// Stays armed while startup has not settled, while any session is at work, or while the idle
/// (`turns: 0`) report has not yet been delivered to the Cloud agent. Disarms once startup has
/// settled, `at_work == 0`, and the idle report was delivered so an idle daemon avoids waking
/// every 20 s to call `spawn_blocking(|| hub.sessions_at_work_detail())`.
pub(super) fn should_arm_renew(settled: bool, at_work: usize, sent_idle: bool) -> bool {
    !settled || at_work > 0 || !sent_idle
}

/// Adds call `id` to session `sid`'s set.
fn insert(sets: &mut BTreeMap<String, BTreeSet<String>>, sid: &str, id: &str) {
    sets.entry(sid.to_owned()).or_default().insert(id.to_owned());
}

/// Removes call `id` from session `sid`'s set, and the set once it is empty.
fn remove(sets: &mut BTreeMap<String, BTreeSet<String>>, sid: &str, id: &str) {
    if let Some(set) = sets.get_mut(sid) {
        set.remove(id);
        if set.is_empty() {
            sets.remove(sid);
        }
    }
}

/// Resolves once `path` exists: at once on a Cloud machine. Elsewhere it waits for a file event in
/// the nearest folder of the path that exists (`/run/cmux-vm-agent`, else `/run`), with no timer,
/// and looks again on each. A watch that cannot start resolves at once (the loop then runs as
/// before: it reports nothing while the socket is absent).
async fn agent_socket_appears(path: &Path) {
    use notify::Watcher as _;
    if path.exists() {
        return;
    }
    // A coalescing slot of one (RFD 0124 R4): each wake looks at the path again, so one waiting
    // stands for any number more. An unbounded channel kept one per event in the folder (`/run`
    // off a Cloud machine, for the daemon's whole life) until the next look.
    let (tx, mut rx) = tokio::sync::mpsc::channel(1);
    let Ok(mut watcher) =
        notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
            if !matches!(&event, Ok(e) if e.kind.is_access()) {
                let _ = tx.try_send(());
            }
        })
    else {
        return;
    };
    let mut watched: Option<std::path::PathBuf> = None;
    loop {
        // Watch before checking, so a socket made in between is seen by the check or wakes the wait.
        let Some(dir) = path.ancestors().skip(1).find(|d| d.is_dir()).map(Path::to_path_buf) else {
            return;
        };
        if watched.as_ref() != Some(&dir) {
            if let Some(old) = watched.take() {
                let _ = watcher.unwatch(&old);
            }
            if watcher.watch(&dir, notify::RecursiveMode::NonRecursive).is_err() {
                return;
            }
            watched = Some(dir);
        }
        if path.exists() || rx.recv().await.is_none() {
            return;
        }
    }
}

/// Follows this daemon's own sessions and reports how many are at work while the Cloud agent's
/// socket is there.
pub(super) async fn activity_loop(hub: Arc<Hub>) {
    let path = super::cloud_handoff::agent_socket();
    // Off a Cloud machine nothing reads the report: no renew tick and no resume subscription (it
    // keeps the hub's resume tick running) until the agent's socket appears (cmux-ad m9).
    agent_socket_appears(&path).await;
    if crate::cloud_host::is_cloud_vm() {
        // ~/README.md: what this machine is and how to get more capacity (`cloud_readme.rs`).
        if let Some(home) = std::env::var_os("HOME").filter(|h| !h.is_empty()) {
            let home = std::path::PathBuf::from(home);
            tokio::task::spawn_blocking(move || {
                if let Err(e) = crate::cloud_readme::ensure(&home) {
                    tracing::warn!(error = %e, "cloud README not written");
                }
            });
        }
    }
    let mut events = hub.subscribe();
    let mut resumes = hub.subscribe_resumes();
    let mut person_prompts = hub.subscribe_person_prompts();
    let mut parked = hub.parked.subscribe();
    let mut tracker = Tracker::new(crate::config::socket_path().to_string_lossy().into_owned());
    // Fire once immediately at start, then arm RENEW only while startup is unsettled, work is
    // running, or delivery failed; disarm completely once settled and idle (`at_work == 0`).
    let mut next_renew: Option<tokio::time::Instant> = Some(tokio::time::Instant::now());
    loop {
        let renew = tokio::select! {
            ev = events.recv() => match ev {
                // Missed events: the count is read again now, and what each session at work
                // waits on is unknown until its turn ends.
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                    tracker.lagged();
                    true
                }
                Err(_) => break,
                Ok(ev) => {
                    if ev.remote.is_some() {
                        continue;
                    }
                    let (dir, kind) = (ev.record.dir.as_str(), ev.record.kind.as_str());
                    if Tracker::is_action(dir, kind) {
                        tracker.acted(ev.record.at);
                    }
                    if dir == "mux" && kind == "turn_result" {
                        tracker.turn_ended(&ev.session_id);
                    }
                    // Only acpmux's own records change what is at work, and a tool call's start
                    // or end what a session waits on; an agent's stream (every token) never does.
                    let phase =
                        dir == "in" && tracker.tool_event(&ev.session_id, kind, &ev.record.msg);
                    if dir != "mux" && !phase {
                        continue;
                    }
                    false
                }
            },
            _ = async {
                if let Some(deadline) = next_renew {
                    tokio::time::sleep_until(deadline).await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => true,
            // After a pause the agent's count may have run out: a line goes at once.
            Ok(()) = resumes.changed() => true,
            // A person's prompt: its time goes at once (the line sees it changed).
            Ok(()) = person_prompts.changed() => false,
            // A call parked or unparked: its phase goes at once.
            Ok(()) = parked.changed() => false,
        };
        if !path.exists() {
            if !tracker.is_sent_idle() || !hub.startup_settled() {
                if renew || next_renew.is_none() {
                    next_renew = Some(tokio::time::Instant::now() + RENEW);
                }
            } else {
                next_renew = None;
            }
            continue;
        }
        // Read before the sessions: once settled, this look already sees adoption's sessions.
        let settled = hub.startup_settled();
        let detail = {
            let hub = hub.clone();
            tokio::task::spawn_blocking(move || hub.sessions_at_work_detail()).await.ok()
        };
        let now = crate::store::now_ms();
        let at_work = match &detail {
            Some(detail) => {
                let ids = detail.iter().map(|s| s.id.as_str()).collect();
                hub.parked.retain_sessions(&ids);
                tracker.set_parked(hub.parked.snapshot());
                tracker.startup(settled);
                tracker.observe(detail, now);
                detail.len()
            }
            // A count that cannot be read is not a known 0.
            None => 1,
        };
        let at_work = reported_at_work(at_work, settled);
        if let Some(at) = hub.last_person_prompt_at() {
            tracker.person_prompted(at);
        }
        let mut sent_line = false;
        if let Some(line) = tracker.line(at_work as u64, renew, now) {
            let mut stale = false;
            if flushes_before(&line) {
                flush_to_disk().await;
                // A turn that started during the flush: the idle line is stale, so it waits and
                // the next tick sends the count anew.
                let hub = hub.clone();
                let busy =
                    tokio::task::spawn_blocking(move || !hub.sessions_at_work_detail().is_empty());
                if busy.await.unwrap_or(true) {
                    tracker.unsent();
                    stale = true;
                }
            }
            if !stale {
                if send(&path, &line).await {
                    sent_line = true;
                } else {
                    tracker.unsent();
                }
            }
        }
        if should_arm_renew(settled, at_work, tracker.is_sent_idle()) {
            if renew || sent_line || next_renew.is_none() {
                next_renew = Some(tokio::time::Instant::now() + RENEW);
            }
        } else {
            next_renew = None;
        }
    }
}

/// The count to report: while startup has not settled, never below 1 (what it has not
/// rebuilt yet may be a running turn). The next tick after it settles sends the real count.
pub(super) fn reported_at_work(at_work: usize, settled: bool) -> usize {
    if settled { at_work } else { at_work.max(1) }
}

/// Whether `line` lets the Cloud pause the machine (no session at work), so the guest's writes
/// are flushed to disk before it goes. A paused machine's files are read from its saved disk
/// without waking it (Freestyle `vm.fs` reads while paused, cmux#36050): a write still in the
/// page cache at the pause is not on that disk, so a chat transcript read from a paused machine
/// missed its last lines (7 appended, 1 readable; after a `sync`, all of them).
pub(super) fn flushes_before(line: &Value) -> bool {
    line.pointer("/acp_activity/turns").and_then(Value::as_u64) == Some(0)
}

/// How long the report waits for the flush: a busy disk never holds the activity line back
/// (the machine is not paused before the next line anyway).
#[cfg(unix)]
const FLUSH_BUDGET: Duration = Duration::from_secs(2);

/// A `sync(2)` still running: a stuck disk holds one blocking thread, never one per report.
#[cfg(unix)]
static FLUSHING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Flushes the machine's dirty pages (`sync(2)`: the agents' transcripts, acpmux's own chat
/// logs) on a blocking thread, waiting at most [`FLUSH_BUDGET`]. While an earlier flush has
/// not returned, it starts none and does not wait. A no-op off Unix: Cloud machines are Linux
/// guests.
async fn flush_to_disk() {
    #[cfg(unix)]
    {
        use std::sync::atomic::Ordering;
        if FLUSHING.swap(true, Ordering::AcqRel) {
            return;
        }
        let flush = tokio::task::spawn_blocking(|| {
            // SAFETY: sync(2) takes no arguments and cannot fail.
            unsafe { libc::sync() };
            FLUSHING.store(false, Ordering::Release);
        });
        let _ = tokio::time::timeout(FLUSH_BUDGET, flush).await;
    }
}

/// One line on its own connection; false when the agent did not take it.
async fn send(path: &Path, line: &Value) -> bool {
    let write = async {
        let mut stream = tokio::net::UnixStream::connect(path).await?;
        stream.write_all(format!("{line}\n").as_bytes()).await?;
        stream.shutdown().await
    };
    matches!(tokio::time::timeout(SEND_TIMEOUT, write).await, Ok(Ok(())))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "cloud_activity_tests.rs"]
mod tests;

#[cfg(test)]
mod renew_idle_tests {
    use super::*;

    #[test]
    fn renew_disarms_only_when_settled_idle_and_delivered() {
        assert!(should_arm_renew(false, 0, true), "unsettled startup keeps renew armed");
        assert!(should_arm_renew(false, 1, false), "unsettled busy keeps renew armed");
        assert!(should_arm_renew(true, 1, false), "active work keeps renew armed");
        assert!(should_arm_renew(true, 0, false), "undelivered idle line keeps renew armed");
        assert!(!should_arm_renew(true, 0, true), "settled idle with delivered 0 disarms renew");
    }

    #[test]
    fn tracker_sent_idle_tracks_delivery_and_unsent() {
        let mut tracker = Tracker::new("/tmp/a.sock".to_owned());
        assert!(!tracker.is_sent_idle());

        let busy = tracker.line(1, false, 1_000);
        assert!(busy.is_some());
        assert!(!tracker.is_sent_idle());

        let idle = tracker.line(0, false, 2_000);
        assert!(idle.is_some());
        assert!(tracker.is_sent_idle());

        tracker.unsent();
        assert!(!tracker.is_sent_idle(), "unsent clears delivered-idle state so renew retries");
    }

    #[tokio::test(start_paused = true)]
    async fn disarmed_renew_parks_indefinitely_and_wakes_immediately_on_notification() {
        let (tx, mut rx) = tokio::sync::watch::channel(0u64);
        let next_renew: Option<tokio::time::Instant> = None;

        let woken = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let woken_task = woken.clone();
        let task = tokio::spawn(async move {
            let mut next_renew = next_renew;
            loop {
                let renew = tokio::select! {
                    _ = async {
                        if let Some(deadline) = next_renew {
                            tokio::time::sleep_until(deadline).await;
                        } else {
                            std::future::pending::<()>().await;
                        }
                    } => true,
                    res = rx.changed() => {
                        if res.is_err() {
                            break;
                        }
                        false
                    }
                };
                woken_task.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                let busy = *rx.borrow() > 0;
                if should_arm_renew(true, usize::from(busy), !busy) {
                    if renew || next_renew.is_none() {
                        next_renew = Some(tokio::time::Instant::now() + RENEW);
                    }
                } else {
                    next_renew = None;
                }
            }
        });

        // Idle for 10 minutes: zero wakeups (previously 30 wakes at RENEW = 20s).
        tokio::time::advance(Duration::from_secs(600)).await;
        tokio::task::yield_now().await;
        assert_eq!(woken.load(std::sync::atomic::Ordering::SeqCst), 0);

        // Notification wakes immediately and re-arms RENEW while busy.
        tx.send(1).unwrap();
        tokio::task::yield_now().await;
        assert_eq!(woken.load(std::sync::atomic::Ordering::SeqCst), 1);

        // RENEW fires at 20s while busy.
        tokio::time::advance(RENEW).await;
        tokio::task::yield_now().await;
        assert_eq!(woken.load(std::sync::atomic::Ordering::SeqCst), 2);

        // Returning to idle wakes once and disarms RENEW again.
        tx.send(0).unwrap();
        tokio::task::yield_now().await;
        assert_eq!(woken.load(std::sync::atomic::Ordering::SeqCst), 3);

        // Another 10 minutes idle: zero wakeups.
        tokio::time::advance(Duration::from_secs(600)).await;
        tokio::task::yield_now().await;
        assert_eq!(woken.load(std::sync::atomic::Ordering::SeqCst), 3);

        drop(tx);
        task.await.unwrap();
    }
}

/// The report a fresh daemon sends for `at_work` at `now_ms`, for scenarios outside this module
/// (`hub/agent_timer_tests.rs`).
#[cfg(test)]
#[path = "cloud_activity_probe_tests.rs"]
pub(crate) mod probe;
