//! A bound machine's reports, sans I/O: methods return requests;
//! [`Session::answered`] takes answers.

use crate::json::JsonField;
use serde_json::Value;
use std::collections::BTreeMap;

use super::sender::{Answer, AttentionQueue, EventOutcome, EventQueue, OpRequest, Reporter};
use super::wake_echo::WakeEcho;
use super::wire::{
    ACP_ACTIVITY_TTL_MS, ACTIVITY_CAPABILITY, ACTIVITY_TURNS_CAPABILITY, ATTENTION_EMIT_OP,
    Activity, ActivityChange, DaemonInfo, EVENT_EMIT_OP, activity_from_daemon,
};
use super::workload::Workload;
use serde_json::json;

pub struct Session {
    pub reporter: Reporter,
    pub events: EventQueue,
    pub attention: AttentionQueue,
    /// The daemon block without `activity` (bind's block).
    base: DaemonInfo,
    /// Latest `activity` (stream or socket).
    own: Activity,
    /// Per-daemon `acp_activity`; adds [`Self::own`].
    acp: AcpActivity,
    /// The daemon's activity stream is live.
    stream_live: bool,
    /// Last `workload.rs` probe; None: unknown.
    workload: Option<Workload>,
    /// Idle window per probe (`machine_config::idle`); None: unset.
    idle_window: Option<u64>,
    /// `pressure.rs` block; None: nothing short.
    pressure: Option<Value>,
    /// Flip/rollback restart: degraded till `identify` ([`Session::after_restart`]).
    awaiting_daemon: bool,
    /// Wake-to-first-echo timing of the latest resume (`wake_echo.rs`).
    wake: WakeEcho,
}

/// Per-daemon acpmux counts and holds (cmux#33330: an idle one's renewal must not
/// replace a busy one's) and last action. Known while any holds.
#[derive(Debug, Default)]
struct AcpActivity {
    /// By the line's `daemon` (its socket path; "" for a daemon that names none).
    daemons: BTreeMap<String, AcpDaemon>,
    /// Lapsed while busy (cmux#33573): turns may still run, so unknown until it reports.
    lapsed_busy: std::collections::BTreeSet<String>,
    /// No `acpmux` process since (census `blind_report`/`no_turns`); None: runs or unknown.
    absent_since: Option<u64>,
    /// No acpmux for [`ACP_ACTIVITY_TTL_MS`] and no count holds: a known 0.
    absent_known: bool,
    last_action_at: Option<u64>,
    /// Newest `last_person_prompt_at` from any daemon; outlives counts, never goes back.
    last_person_prompt_at: Option<u64>,
}

#[derive(Debug)]
struct AcpDaemon {
    sessions: u64,
    expires_at: u64,
    /// `phases`: relayed flag, one entry per busy session.
    phases: Option<(bool, Vec<Value>)>,
    /// Sent `"turn_end": 1`: its 0 means nothing pending.
    turn_end: bool,
}

/// A line's `phases`, or None if unreadable (turns need `phase`, `since`) or turns ≠
/// count: fewer turns must never read as complete.
fn read_phases(line: &Value, sessions: u64) -> Option<(bool, Vec<Value>)> {
    let block = line.field("phases");
    let turns = block.field("turns").as_array()?;
    let valid = turns.iter().all(|t| {
        t.field("phase").as_str().is_some_and(|p| !p.is_empty() && p.len() <= 32)
            && t.field("since").as_u64().is_some()
    });
    if !valid || turns.len() as u64 != sessions {
        return None;
    }
    Some((block.field("relayed").as_bool() == Some(true), turns.clone()))
}

impl AcpActivity {
    /// Every daemon's sessions at work.
    fn sessions(&self) -> u64 {
        self.daemons.values().map(|d| d.sessions).sum()
    }

    /// Known: some count holds, none lapsed busy.
    fn known(&self) -> bool {
        (!self.daemons.is_empty() || self.absent_known) && self.lapsed_busy.is_empty()
    }

    /// `Some(false)`: no `acpmux` runs. acpmux starts on demand, so an unused machine hears no
    /// line and Cloud held it `blind_report` to the backstop. A count lifetime with no
    /// acpmux makes 0 known, unless one lapsed busy (cmux#33573); a starting one reports
    /// work until settled (cloud_activity.rs).
    fn presence(&mut self, running: Option<bool>, now: u64) {
        self.absent_since = match running {
            Some(false) => Some(self.absent_since.unwrap_or(now)),
            _ => None,
        };
        self.absent_known = self.daemons.is_empty()
            && self.absent_since.is_some_and(|at| now.saturating_sub(at) >= ACP_ACTIVITY_TTL_MS);
    }

    /// Drops lapsed counts, noting busy ones.
    fn expire(&mut self, now: u64) {
        let lapsed = &mut self.lapsed_busy;
        self.daemons.retain(|id, d| {
            let holds = d.expires_at > now;
            if !holds && d.sessions > 0 {
                lapsed.insert(id.clone());
            }
            holds
        });
    }

    /// When the first daemon's count lapses.
    fn next_expiry(&self) -> Option<u64> {
        self.daemons.values().map(|d| d.expires_at).min()
    }

    /// 0 means nothing pending: known, and every holding daemon sent `turn_end` 1.
    fn turn_end(&self) -> bool {
        self.known() && !self.daemons.is_empty() && self.daemons.values().all(|d| d.turn_end)
    }

    /// All daemons' turns, relayed iff all are; None unless known and all sent phases.
    fn phases(&self) -> Option<Value> {
        if !self.known() || self.daemons.is_empty() {
            return None;
        }
        let mut relayed = true;
        let mut turns = Vec::new();
        for d in self.daemons.values() {
            let (r, t) = d.phases.as_ref()?;
            relayed &= *r;
            turns.extend(t.iter().cloned());
        }
        Some(json!({"relayed": relayed, "turns": turns}))
    }
}

/// Whether `next` gains `activity` (stream live) or `activity-turns` (count known) over
/// `prev`. Before that the Cloud reads `blind_report` (cmux-platform `Census.ts`
/// `blindCauseOf`) and never pauses, so that report skips the 10 s floor
/// (`Reporter::trigger_now`); else a start stayed blind up to 10 s more.
fn sight_gained(prev: &DaemonInfo, next: &DaemonInfo) -> bool {
    let has = |d: &DaemonInfo, cap: &str| d.capabilities.iter().any(|c| c == cap);
    [ACTIVITY_CAPABILITY, ACTIVITY_TURNS_CAPABILITY]
        .iter()
        .any(|cap| has(next, cap) && !has(prev, cap))
}

fn phase_key(phases: &Option<Value>) -> Option<(bool, Vec<(String, u64)>)> {
    let phases = phases.as_ref()?;
    let turns = phases.field("turns").as_array()?;
    let key = turns
        .iter()
        .map(|t| {
            (
                t.field("phase").as_str().unwrap_or("").to_owned(),
                t.field("since").as_u64().unwrap_or(0),
            )
        })
        .collect();
    Some((phases.field("relayed").as_bool() == Some(true), key))
}

/// A log line for the journal, if any.
pub type Note = Option<String>;

impl Session {
    pub fn new(machine: &str, daemon: DaemonInfo, heartbeat_ms: u64) -> Session {
        let base = daemon.with_activity(false, false, false);
        Session {
            reporter: Reporter::new(machine, base.clone()).with_heartbeat_ms(heartbeat_ms),
            events: EventQueue::new(machine),
            attention: AttentionQueue::new(machine),
            base,
            own: Activity::default(),
            acp: AcpActivity::default(),
            stream_live: false,
            workload: None,
            idle_window: None,
            pressure: None,
            awaiting_daemon: false,
            wake: WakeEcho::default(),
        }
    }

    /// `restarted`: a flip's or rollback's queued restart (`updater/gate.rs`): reports say
    /// `degraded` until `identify` ([`Session::daemon_identified`]), then `running`; else the
    /// bake's block says `running` at once and the Cloud hands out a spare whose chat never
    /// connects (2026-11-15 04:23Z, claimed 41 s after the flip).
    pub fn after_restart(mut self, restarted: bool) -> Session {
        if restarted {
            self.awaiting_daemon = true;
            self.reporter.replace_state(super::sender::MachineState::Degraded);
        }
        self
    }

    /// After bind and after every start of the agent: one report.
    pub fn start(&mut self, now: u64) -> Vec<OpRequest> {
        self.reporter.trigger("start", now).into_iter().collect()
    }

    /// Guest resumed (clock-set wake, same instance id): `resume` report; `wake_echo.rs` timing.
    pub fn resume(&mut self, now: u64, wall: u64) -> Vec<OpRequest> {
        self.resume_with_sockets(now, wall, None)
    }

    /// [`Session::resume`] plus waking sockets, read pre-pool-drop (`wake_sockets.rs`).
    pub fn resume_with_sockets(
        &mut self,
        now: u64,
        wall: u64,
        sockets: Option<Value>,
    ) -> Vec<OpRequest> {
        if let Some(ended) = self.wake.resumed(now, wall) {
            self.reporter.replace_wake(Some(ended));
        }
        if let Some(sockets) = sockets {
            self.wake.sockets(sockets);
        }
        self.reporter.trigger("resume", now).into_iter().collect()
    }

    /// One `subscribe-activity` snapshot or `activity-changed` event.
    pub fn daemon_activity(&mut self, activity: &Value, now: u64) -> Vec<OpRequest> {
        let mut out = match self.wake.daemon_activity(activity) {
            Some(block) => self.reporter.set_wake(block, now).into_iter().collect(),
            None => Vec::new(),
        };
        out.extend(self.own_activity(&activity_from_daemon(activity), now));
        out
    }

    /// The wake being timed, or else the last one timed (the role's state file).
    pub fn wake_latest(&self) -> Option<Value> {
        self.wake.latest()
    }

    /// The daemon's or the socket's activity changed: every change is reported.
    fn own_activity(&mut self, change: &ActivityChange, now: u64) -> Vec<OpRequest> {
        change.apply(&mut self.own);
        let activity = self.activity();
        self.reporter.set_activity(activity, true, now).into_iter().collect()
    }

    /// One daemon's `{turns, last_agent_action_at, daemon}`: holds [`ACP_ACTIVITY_TTL_MS`].
    fn acp_activity(&mut self, line: &Value, now: u64) -> Vec<OpRequest> {
        let id = line.field("daemon").as_str().unwrap_or("").to_owned();
        let sessions = line.field("turns").as_u64().unwrap_or(0);
        let at = line.field("last_agent_action_at").as_u64().filter(|ms| *ms > 0);
        self.acp.last_action_at = self.acp.last_action_at.max(at);
        let prompt = line.field("last_person_prompt_at").as_u64().filter(|ms| *ms > 0);
        self.acp.last_person_prompt_at = self.acp.last_person_prompt_at.max(prompt);
        self.acp.lapsed_busy.remove(&id);
        self.acp.absent_known = false;
        let phases = read_phases(line, sessions);
        let turn_end = line.field("turn_end").as_u64() == Some(1);
        let expires_at = now + ACP_ACTIVITY_TTL_MS;
        self.acp.daemons.insert(id, AcpDaemon { sessions, expires_at, phases, turn_end });
        self.acp_refresh(now)
    }

    /// Block and activity update together: an expiry's report never says known (cmux#33331).
    fn acp_refresh(&mut self, now: u64) -> Vec<OpRequest> {
        let daemon = self.daemon_now();
        let block_changed = &daemon != self.reporter.daemon();
        let gained = sight_gained(self.reporter.daemon(), &daemon);
        self.reporter.replace_daemon(daemon);
        let mut out = self.acp_changed(now);
        if gained && out.is_empty() {
            out.extend(self.reporter.trigger_now("daemon", now));
        } else if block_changed && out.is_empty() {
            out.extend(self.reporter.trigger("daemon", now));
        }
        out
    }

    /// Reports when the open-session count changes, a session's phase or since changes (the
    /// Cloud sleeps mid-turn from the last report), or with none open a time changes (idle
    /// counts from it). A person's prompt always reports: it opens the post-chat warm window.
    fn acp_changed(&mut self, now: u64) -> Vec<OpRequest> {
        let activity = self.activity();
        let reported = self.reporter.activity();
        let report = activity.active_sessions != reported.active_sessions
            || phase_key(&activity.phases) != phase_key(&reported.phases)
            || activity.last_person_prompt_at != reported.last_person_prompt_at
            || (activity.active_sessions == 0 && activity != *reported);
        self.reporter.set_activity(activity, report, now).into_iter().collect()
    }

    /// The activity a report carries: the daemon's plus acpmux's, and the workload.
    fn activity(&self) -> Activity {
        let mut activity = self.own.with_acp(
            self.acp.sessions(),
            self.acp.last_action_at,
            self.acp.phases(),
            self.acp.last_person_prompt_at,
        );
        activity.workload = self.workload.as_ref().map(Workload::to_json);
        activity.idle_window_seconds = self.idle_window;
        activity.pressure = self.pressure.clone();
        activity
    }

    /// `activity`: live; `activity-turns`: + count known; `activity-phases`: + phases;
    /// `activity-turn-end`: + all promised; `activity-workload`: + probe reads;
    /// `acpmux-ready`: a daemon holds.
    fn daemon_now(&self) -> DaemonInfo {
        self.base
            .with_activity(self.stream_live, self.acp.known(), self.acp.phases().is_some())
            .with_turn_end(self.acp.turn_end())
            .with_workload(self.workload.is_some())
            .with_acpmux_ready(!self.acp.daemons.is_empty())
    }

    /// `workload.rs` probe (None: unread). Reports on busy/quiet, ports, timers, a new quiet
    /// period, or the probe (un)reading; CPU users ride along.
    pub fn workload(&mut self, seen: Option<Workload>, now: u64) -> Vec<OpRequest> {
        let next = match (seen, &self.workload) {
            (Some(seen), Some(cur)) if seen.key() == cur.key() => return Vec::new(),
            (seen, _) => seen,
        };
        if next.is_none() && self.workload.is_none() {
            return Vec::new();
        }
        self.workload = next;
        self.reporter.replace_daemon(self.daemon_now());
        let activity = self.activity();
        self.reporter.set_activity(activity, true, now).into_iter().collect()
    }

    /// `acpmux` running (None: unread); reports when known flips ([`AcpActivity::presence`]).
    pub fn acpmux_running(&mut self, running: Option<bool>, now: u64) -> Vec<OpRequest> {
        let was = self.acp.known();
        self.acp.presence(running, now);
        if self.acp.known() == was {
            return Vec::new();
        }
        self.acp_refresh(now)
    }

    /// `pressure.rs` block (None: nothing short); changes report for the Cloud's sizer;
    /// newly short skips the floor (`pressure::rose`, `Reporter::trigger_now`).
    pub fn pressure(&mut self, block: Option<Value>, now: u64) -> Vec<OpRequest> {
        if block == self.pressure {
            return Vec::new();
        }
        let urgent = super::pressure::rose(self.pressure.as_ref(), block.as_ref());
        self.pressure = block;
        let activity = self.activity();
        if urgent {
            let _ = self.reporter.set_activity(activity, false, now);
            return self.reporter.trigger_now("pressure", now).into_iter().collect();
        }
        self.reporter.set_activity(activity, true, now).into_iter().collect()
    }

    /// The pressure block as last set (None: nothing short).
    pub fn pressure_block(&self) -> Option<&Value> {
        self.pressure.as_ref()
    }

    /// Idle window (`machine_config::idle::read`); changes report: the Cloud pauses by it.
    pub fn idle_window(&mut self, seconds: Option<u64>, now: u64) -> Vec<OpRequest> {
        if seconds == self.idle_window {
            return Vec::new();
        }
        self.idle_window = seconds;
        let activity = self.activity();
        self.reporter.set_activity(activity, true, now).into_iter().collect()
    }

    /// Updater block for `start`'s first report.
    pub fn with_updater(mut self, block: Option<Value>) -> Session {
        let _ = self.reporter.set_updater(block, false, 0);
        self
    }

    /// Updater block (`updater/look.rs` `report`); outcome, reason, run or swap changes report.
    pub fn updater(&mut self, block: Option<Value>, now: u64) -> Vec<OpRequest> {
        let cur = self.reporter.updater().cloned();
        let changed =
            crate::updater::look::report_key(&block) != crate::updater::look::report_key(&cur);
        self.reporter.set_updater(block, changed, now).into_iter().collect()
    }

    /// Advertise `activity` only while live.
    pub fn activity_stream(&mut self, connected: bool, now: u64) -> Vec<OpRequest> {
        self.stream_live = connected;
        self.daemon_block(now)
    }

    /// `identify` answered: a differing block (`daemon_info_from_identify`) replaces ours and
    /// reports at once. The first `identify` races the host's start and takes the bake's
    /// `/etc/cmux/daemon.json`, so post-update reports named the old build and the Cloud
    /// (`IdlePolicy.ts` `UpdateSettle`) read each restart as agent action: untouched machines
    /// never paused (staging machine-idle-pause, 2026-11-07 and 2026-11-08). After
    /// [`Session::after_restart`] this also turns `running`, same report.
    pub fn daemon_identified(&mut self, daemon: &DaemonInfo, now: u64) -> Vec<OpRequest> {
        let ready = std::mem::take(&mut self.awaiting_daemon);
        if ready {
            self.reporter.replace_state(super::sender::MachineState::Running);
        }
        let base = daemon.with_activity(false, false, false);
        let block = if base == self.base {
            false
        } else {
            self.base = base;
            let daemon = self.daemon_now();
            let changed = &daemon != self.reporter.daemon();
            self.reporter.replace_daemon(daemon);
            changed
        };
        let reason = match (block, ready) {
            (true, true) => "daemon+state",
            (true, false) => "daemon",
            (false, true) => "state",
            (false, false) => return Vec::new(),
        };
        self.reporter.trigger(reason, now).into_iter().collect()
    }

    /// Reports `daemon_now` when it changed.
    fn daemon_block(&mut self, now: u64) -> Vec<OpRequest> {
        let daemon = self.daemon_now();
        if &daemon == self.reporter.daemon() {
            return Vec::new();
        }
        if sight_gained(self.reporter.daemon(), &daemon) {
            self.reporter.replace_daemon(daemon);
            return self.reporter.trigger_now("daemon", now).into_iter().collect();
        }
        self.reporter.set_daemon(daemon, now).into_iter().collect()
    }

    /// One agent-socket line: `activity`, `acp_activity`, `event` or `resume`.
    pub fn line(&mut self, line: &str, now: u64) -> (Vec<OpRequest>, Note) {
        if line.trim().is_empty() {
            return (Vec::new(), None);
        }
        let msg: Value = match serde_json::from_str(line) {
            Ok(msg) => msg,
            Err(e) => return (Vec::new(), Some(format!("socket line refused: {e}"))),
        };
        let mut out = Vec::new();
        let mut note = None;
        if msg.field("activity").is_object() {
            let change = ActivityChange::from_json(msg.field("activity"));
            out.extend(self.own_activity(&change, now));
        }
        if msg.field("acp_activity").is_object() {
            out.extend(self.acp_activity(msg.field("acp_activity"), now));
        }
        if msg.field("event").is_object() {
            let event = msg.field("event");
            let kind = event.field("kind").as_str().unwrap_or("");
            let at = event.field("at").as_u64().unwrap_or(0);
            match self.events.emit(kind, at, event.field("data").clone()) {
                Ok(req) => out.extend(req),
                Err(e) => note = Some(format!("socket line refused: {e}")),
            }
        }
        if msg.field("attention").is_object() {
            match self.attention.emit(msg.field("attention")) {
                Ok(Some(req)) => out.push(req),
                Ok(None) => {}
                Err(e) => note = Some(format!("socket line refused: {e}")),
            }
        }
        if *msg.field("resume") == true {
            out.extend(self.reporter.trigger("resume", now));
        }
        (out, note)
    }

    /// Runs the due deadlines of both senders.
    pub fn fire(&mut self, now: u64) -> Vec<OpRequest> {
        let mut out = Vec::new();
        if self.acp.next_expiry().is_some_and(|at| at <= now) {
            // A daemon went quiet: drop its count; unknown if none left or one lapsed busy.
            self.acp.expire(now);
            out.extend(self.acp_refresh(now));
        }
        if let Some(block) = self.wake.fire(now) {
            out.extend(self.reporter.set_wake(block, now));
        }
        out.extend(self.reporter.fire(now));
        out.extend(self.events.fire(now));
        if let Some(req) = self.attention.fire(now) {
            out.push(req);
        }
        out
    }

    /// The answer to `request`; returns what to send next and a log line.
    pub fn answered(
        &mut self,
        request: &OpRequest,
        answer: &Answer,
        now: u64,
        random: f64,
    ) -> (Vec<OpRequest>, Note) {
        if request.op == EVENT_EMIT_OP {
            let (outcome, next) = self.events.finished(answer, now, random);
            let note = match outcome {
                EventOutcome::Dropped(why) => Some(format!("event dropped: {why}")),
                _ => None,
            };
            return (next.into_iter().collect(), note);
        }
        if request.op == ATTENTION_EMIT_OP {
            let (outcome, next) = self.attention.finished(answer, now, random);
            let note = match outcome {
                EventOutcome::Dropped(why) => Some(format!("attention dropped: {why}")),
                _ => None,
            };
            return (next.into_iter().collect(), note);
        }
        let note = Some(report_note(&request.reason, answer));
        if answer.ok() {
            self.wake.report_ok(now);
        }
        (self.reporter.finished(answer, now, random).into_iter().collect(), note)
    }

    pub fn next_deadline(&self) -> Option<u64> {
        [
            self.reporter.next_deadline(),
            self.events.next_deadline(),
            self.attention.next_deadline(),
            self.acp.next_expiry(),
            self.wake.next_deadline(),
        ]
        .into_iter()
        .flatten()
        .min()
    }
}

/// `report <reason> applied|held|failed[ HTTP n]` (the smoke greps it).
pub fn report_note(reason: &str, answer: &Answer) -> String {
    match answer {
        Answer::Http { status: 200, body } if *body.field("ok") == true => {
            let applied = *body.field("value").field("applied") == true;
            format!("report {reason} {}", if applied { "applied" } else { "held" })
        }
        Answer::Http { status, .. } => format!("report {reason} failed HTTP {status}"),
        Answer::Transport => format!("report {reason} failed"),
    }
}

#[cfg(test)]
#[path = "session_tests.rs"]
mod tests;
