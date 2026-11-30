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
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn socket_attention_becomes_the_vm_principal_op() {
        let mut session = Session::new(
            "vm_m0000000000000000001",
            DaemonInfo { version: "test".into(), capabilities: vec![] },
            60_000,
        );
        let line = json!({
            "attention": {
                "event_id": "attn_1", "kind": "question", "session": "acp_s1",
                "title": "Cloud chat", "occurred_at": 1_790_000_000_000u64
            }
        })
        .to_string();
        let (requests, note) = session.line(&line, 1);
        assert!(note.is_none());
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].op, ATTENTION_EMIT_OP);
        assert_eq!(requests[0].params["event_id"], "attn_1");
        assert!(requests[0].params.get("body").is_none());
        let (next, note) = session.answered(
            &requests[0],
            &Answer::Http { status: 200, body: json!({"ok": true}) },
            2,
            0.5,
        );
        assert!(note.is_none());
        assert!(next.is_empty());
        assert_eq!(session.attention.len(), 0);
    }
    /// M3: `acpmux-ready` on after acpmux's first line, stream or not; off at lapse.
    #[test]
    fn acpmux_ready_is_pushed_when_a_daemon_reports_and_dropped_when_it_lapses() {
        use super::super::wire::ACPMUX_READY_CAPABILITY;
        let ready = |r: &OpRequest| {
            r.params["daemon"]["capabilities"]
                .as_array()
                .unwrap()
                .contains(&json!(ACPMUX_READY_CAPABILITY))
        };
        let mut s = session();
        let start = s.start(0);
        assert!(!ready(&start[0]), "no acpmux line yet: not ready");
        s.answered(&start[0], &ok(), 0, 0.5);
        let (r, _) =
            s.line(&json!({"acp_activity": {"turns": 0, "daemon": "/a.sock"}}).to_string(), 20_000);
        assert_eq!(r.len(), 1, "acpmux's first line is reported at once");
        assert!(ready(&r[0]), "acpmux answered: ready");
        s.answered(&r[0], &ok(), 20_000, 0.5);
        let r = s.fire(20_000 + ACP_ACTIVITY_TTL_MS);
        assert_eq!(r.len(), 1, "one report for the lapse");
        assert!(!ready(&r[0]), "acpmux stopped reporting: not ready");
    }

    fn session() -> Session {
        Session::new(
            "vm_m0000000000000000001",
            DaemonInfo { version: "test".into(), capabilities: vec![] },
            3_600_000,
        )
    }

    fn ok() -> Answer {
        Answer::Http { status: 200, body: json!({"ok": true, "value": {"applied": true}}) }
    }

    fn acp(turns: u64, at: Option<u64>) -> String {
        let mut a = json!({"turns": turns});
        if let Some(at) = at {
            a["last_agent_action_at"] = json!(at);
        }
        json!({"acp_activity": a}).to_string()
    }

    /// Unattached Cloud chat mid-turn counts; its end drops it and is the last action.
    #[test]
    fn a_running_acpmux_turn_with_no_attached_client_is_active_until_it_ends() {
        let mut s = session();
        let start = s.start(0);
        s.answered(&start[0], &ok(), 0, 0.5);
        let idle = json!({"attached_clients": 0, "live_agents": 0});
        let r = s.daemon_activity(&idle, 100);
        assert!(r.is_empty(), "inside the 10 s window");
        // Past the window: the held report goes with 0 sessions.
        let r = s.fire(20_000);
        assert_eq!(r[0].params["activity"]["active_sessions"], 0);
        s.answered(&r[0], &ok(), 20_000, 0.5);

        let (r, note) = s.line(&acp(1, Some(1_790_000_000_000)), 40_000);
        assert!(note.is_none());
        assert_eq!(r.len(), 1, "a turn that starts is reported at once");
        assert_eq!(r[0].params["activity"]["active_sessions"], 1);
        assert_eq!(r[0].params["activity"]["last_agent_action_at"], 1_790_000_000_000u64);
        s.answered(&r[0], &ok(), 40_000, 0.5);

        // The daemon's own change never overwrites acpmux's count.
        let r = s.daemon_activity(&idle, 60_000);
        assert_eq!(r[0].params["activity"]["active_sessions"], 1);
        s.answered(&r[0], &ok(), 60_000, 0.5);

        // Newer action, same count: no report.
        let (r, _) = s.line(&acp(1, Some(1_790_000_020_000)), 80_000);
        assert!(r.is_empty(), "no report for a renewal while a turn runs");
        assert_eq!(s.reporter.activity().last_agent_action_at, Some(1_790_000_020_000));

        // The turn ends: the count drops and the end time is the last agent action.
        let end = 1_790_000_030_000u64;
        let (r, _) = s.line(&acp(0, Some(end)), 90_000);
        assert_eq!(r.len(), 1);
        assert_eq!(r[0].params["activity"]["active_sessions"], 0);
        assert_eq!(r[0].params["activity"]["last_agent_action_at"], end);
        assert_eq!(s.acp.next_expiry(), Some(90_000 + ACP_ACTIVITY_TTL_MS), "known until then");
    }

    /// Counts add up: an attached client and a running turn are two open sessions.
    #[test]
    fn the_daemon_count_and_acpmux_turns_add_up() {
        let mut s = session();
        s.line(&acp(2, None), 0);
        s.daemon_activity(&json!({"attached_clients": 1, "live_agents": 0}), 0);
        assert_eq!(s.reporter.activity().active_sessions, 3);
        s.line(&json!({"activity": {"active_sessions": 0}}).to_string(), 0);
        assert_eq!(
            s.reporter.activity().active_sessions,
            2,
            "a socket activity line keeps acpmux's"
        );
    }

    /// Attached clients report apart (`attached_clients`, within `active_sessions`) with last
    /// input, so the input-only policy tells an idle attached app from work.
    #[test]
    fn an_attached_client_is_reported_apart_from_agents_and_turns() {
        let mut s = session();
        let start = s.start(0);
        s.answered(&start[0], &ok(), 0, 0.5);
        let input = 1_790_000_000_000u64;
        let attached =
            json!({"attached_clients": 1, "live_agents": 0, "last_user_input_at_ms": input});
        s.daemon_activity(&attached, 100);
        let r = s.fire(20_000);
        assert_eq!(r[0].params["activity"]["active_sessions"], 1);
        assert_eq!(r[0].params["activity"]["attached_clients"], 1);
        assert_eq!(r[0].params["activity"]["last_user_input_at"], input);
        s.answered(&r[0], &ok(), 20_000, 0.5);

        // Agents and turns aren't attached clients.
        s.daemon_activity(&json!({"attached_clients": 1, "live_agents": 1}), 40_000);
        s.line(&acp(1, None), 40_000);
        let a = s.reporter.activity().to_json();
        assert_eq!(a["active_sessions"], 3);
        assert_eq!(a["attached_clients"], 1);

        // A socket activity line names no attached clients: its whole count is in use.
        s.line(&json!({"activity": {"active_sessions": 2}}).to_string(), 50_000);
        let a = s.reporter.activity().to_json();
        assert_eq!(a["active_sessions"], 3);
        assert_eq!(a["attached_clients"], 0);
    }

    /// A dead acpmux's mid-turn count expires after the TTL.
    #[test]
    fn an_acpmux_count_not_renewed_expires() {
        let mut s = session();
        let start = s.start(0);
        s.answered(&start[0], &ok(), 0, 0.5);
        let (r, _) = s.line(&acp(1, Some(5)), 20_000);
        s.answered(&r[0], &ok(), 20_000, 0.5);
        assert_eq!(s.next_deadline(), Some(20_000 + ACP_ACTIVITY_TTL_MS));
        assert!(s.fire(20_000 + ACP_ACTIVITY_TTL_MS - 1).is_empty());
        let r = s.fire(20_000 + ACP_ACTIVITY_TTL_MS);
        assert_eq!(r.len(), 1);
        assert_eq!(r[0].params["activity"]["active_sessions"], 0);
        assert_eq!(r[0].params["activity"]["last_agent_action_at"], 5);
    }

    /// `activity-turns` only once acpmux reports: a fresh agent's 0 is unknown.
    #[test]
    fn activity_turns_is_advertised_only_while_acpmux_reports() {
        use super::super::wire::{
            ACTIVITY_CAPABILITY, ACTIVITY_PHASES_CAPABILITY, ACTIVITY_TURNS_CAPABILITY,
        };
        let base = DaemonInfo { version: "v".into(), capabilities: vec!["fs-v1".into()] };
        let both = base.with_activity(true, true, false);
        assert_eq!(both.capabilities, ["fs-v1", ACTIVITY_CAPABILITY, ACTIVITY_TURNS_CAPABILITY]);
        assert_eq!(both.with_activity(true, true, false), both, "never twice");
        assert_eq!(
            both.with_activity(true, false, true).capabilities,
            ["fs-v1", ACTIVITY_CAPABILITY],
            "never `activity-phases` without `activity-turns`"
        );
        assert_eq!(both.with_activity(false, true, true), base, "never without `activity`");
        assert_eq!(
            base.with_activity(true, true, true).capabilities,
            ["fs-v1", ACTIVITY_CAPABILITY, ACTIVITY_TURNS_CAPABILITY, ACTIVITY_PHASES_CAPABILITY]
        );

        let caps = |s: &Session| s.reporter.daemon().capabilities.clone();
        let mut s = session();
        s.activity_stream(true, 0);
        assert_eq!(caps(&s), [ACTIVITY_CAPABILITY], "a fresh agent: no word from acpmux yet");
        s.line(&acp(0, None), 1_000);
        assert_eq!(
            caps(&s),
            [
                ACTIVITY_CAPABILITY,
                ACTIVITY_TURNS_CAPABILITY,
                super::super::wire::ACPMUX_READY_CAPABILITY
            ]
        );
        s.line(&acp(0, None), 21_000);
        s.fire(21_000 + ACP_ACTIVITY_TTL_MS);
        assert_eq!(caps(&s), [ACTIVITY_CAPABILITY], "acpmux went quiet");
    }

    /// Staging 2026-11-07/08: post-update reports named the bake's build. The live `identify`
    /// replaces it, keeping activity caps, and reports at once.
    #[test]
    fn the_running_session_hosts_identify_replaces_the_bakes_daemon_block() {
        use super::super::wire::{
            ACPMUX_READY_CAPABILITY, ACTIVITY_CAPABILITY, ACTIVITY_TURNS_CAPABILITY,
        };
        let baked = DaemonInfo { version: "0.1.0+aaaaaaaaaaaa".into(), capabilities: vec![] };
        let mut s = Session::new("vm_m0000000000000000001", baked.clone(), 3_600_000);
        let start = s.start(0);
        assert_eq!(start[0].params["daemon"]["version"], "0.1.0+aaaaaaaaaaaa");
        s.answered(&start[0], &ok(), 0, 0.5);
        // Each blind-ending report goes at once.
        for req in s.activity_stream(true, 1_000) {
            s.answered(&req, &ok(), 1_000, 0.5);
        }
        for req in s.line(&acp(0, None), 2_000).0 {
            s.answered(&req, &ok(), 2_000, 0.5);
        }
        for req in s.fire(20_000) {
            s.answered(&req, &ok(), 20_000, 0.5);
        }

        // The same block (or the same one with activity capabilities) changes nothing.
        assert!(s.daemon_identified(&baked, 30_000).is_empty());
        assert!(s.daemon_identified(&baked.with_activity(true, true, false), 30_000).is_empty());

        let running = DaemonInfo { version: "0.1.0+bbbbbbbbbbbb".into(), capabilities: vec![] };
        let r = s.daemon_identified(&running, 40_000);
        assert_eq!(r.len(), 1, "a new build is reported at once");
        assert_eq!(r[0].params["daemon"]["version"], "0.1.0+bbbbbbbbbbbb");
        assert_eq!(
            r[0].params["daemon"]["capabilities"],
            json!([ACTIVITY_CAPABILITY, ACTIVITY_TURNS_CAPABILITY, ACPMUX_READY_CAPABILITY]),
            "the stream and acpmux's count still hold"
        );
        s.answered(&r[0], &ok(), 40_000, 0.5);
        assert!(s.daemon_identified(&running, 60_000).is_empty(), "reported once");
    }

    /// Lead, 2026-11-13: updater outcome in sawBuild. The first post-restart report carries
    /// the swap; a same-outcome check sends none, a new one does.
    #[test]
    fn the_report_carries_the_updaters_block_and_goes_when_its_outcome_changes() {
        let baked = DaemonInfo { version: "0.1.0+bbbbbbbbbbbb".into(), capabilities: vec![] };
        let swapped = json!({"outcome": "swapped", "at": 1_000, "seen_at": 500, "waited": "busy:turn",
                             "swapped": {"commit": "bbbbbbbbbbbb", "at": 1_000}});
        let mut s = Session::new("vm_m0000000000000000001", baked, 3_600_000)
            .with_updater(Some(swapped.clone()));
        let start = s.start(0);
        assert_eq!(start.len(), 1);
        assert_eq!(start[0].params["updater"], swapped);
        s.answered(&start[0], &ok(), 0, 0.5);

        let mut later = swapped;
        later["at"] = json!(16_000);
        assert!(s.updater(Some(later), 20_000).is_empty(), "only its time moved");
        let current = json!({"outcome": "current", "at": 46_000, "seen_at": 500, "waited": "busy:turn",
                             "swapped": {"commit": "bbbbbbbbbbbb", "at": 1_000}});
        let r = s.updater(Some(current.clone()), 50_000);
        assert_eq!(r.len(), 1, "a new outcome is reported");
        assert_eq!(r[0].params["updater"], current);
    }

    /// Census 2026-11-28 13:35Z: `blind_report` 0.050 of running minutes, `no_stream` on 275
    /// of 470 machines. Gaining `activity` or `activity-turns` skips the 10 s floor; else waits.
    #[test]
    fn the_report_that_ends_blind_goes_past_the_floor() {
        let mut s = session();
        let has = |r: &OpRequest, cap: &str| {
            r.params["daemon"]["capabilities"].as_array().unwrap().iter().any(|c| c == cap)
        };
        for req in s.start(0) {
            s.answered(&req, &ok(), 0, 0.5);
        }
        let r = s.activity_stream(true, 2_000);
        assert_eq!(r.len(), 1, "the stream going live is reported at once, not at 10 s");
        assert!(has(&r[0], ACTIVITY_CAPABILITY));
        s.answered(&r[0], &ok(), 2_000, 0.5);

        let r = s.line(&acp_from("/a.sock", 0), 3_000).0;
        assert_eq!(r.len(), 1, "acpmux's count becoming known is reported at once");
        assert!(has(&r[0], ACTIVITY_TURNS_CAPABILITY));
        s.answered(&r[0], &ok(), 3_000, 0.5);

        let r = s.line(&acp_from("/a.sock", 1), 4_000).0;
        assert!(r.is_empty(), "a count change that gains no sight keeps the floor");
        assert_eq!(s.fire(13_000).len(), 1, "and goes at the floor");
    }

    fn acp_from(daemon: &str, turns: u64) -> String {
        json!({"acp_activity": {"turns": turns, "daemon": daemon}}).to_string()
    }

    /// `activity-turn-end` needs `"turn_end": 1` from all daemons (old+new: none) and goes
    /// when counts lapse.
    #[test]
    fn activity_turn_end_needs_every_daemons_promise() {
        use super::super::wire::{
            ACTIVITY_CAPABILITY, ACTIVITY_TURN_END_CAPABILITY, ACTIVITY_TURNS_CAPABILITY,
        };
        let new = |daemon: &str, turns: u64| {
            json!({"acp_activity": {"turns": turns, "daemon": daemon, "turn_end": 1}}).to_string()
        };
        let has = |s: &Session| {
            s.reporter.daemon().capabilities.iter().any(|c| c == ACTIVITY_TURN_END_CAPABILITY)
        };
        let base = DaemonInfo { version: "v".into(), capabilities: vec![] };
        assert_eq!(
            base.with_activity(true, false, false).with_turn_end(true).capabilities,
            [ACTIVITY_CAPABILITY],
            "never without `activity-turns`"
        );
        assert_eq!(
            base.with_activity(true, true, false).with_turn_end(true).capabilities,
            [ACTIVITY_CAPABILITY, ACTIVITY_TURNS_CAPABILITY, ACTIVITY_TURN_END_CAPABILITY]
        );

        // Old: no `turn_end` field, no capability.
        let mut s = session();
        s.activity_stream(true, 0);
        s.line(&acp_from("/a.sock", 0), 1_000);
        assert!(s.reporter.daemon().capabilities.iter().any(|c| c == ACTIVITY_TURNS_CAPABILITY));
        assert!(!has(&s), "an acpmux older than `turn_end`");
        // A version this agent does not know is no promise either.
        s.line(
            &json!({"acp_activity": {"turns": 0, "daemon": "/a.sock", "turn_end": 2}}).to_string(),
            2_000,
        );
        assert!(!has(&s));

        // New: the same daemon now promises it.
        s.line(&new("/a.sock", 0), 3_000);
        assert!(has(&s));
        s.line(&new("/a.sock", 1), 4_000);
        assert!(has(&s), "the promise holds while a turn runs too");

        // Mixed: a second, older daemon takes it away until it lapses.
        s.line(&acp_from("/b.sock", 0), 5_000);
        assert!(!has(&s), "one daemon's 0 may hide pending work");
        s.line(&new("/a.sock", 0), 5_000 + ACP_ACTIVITY_TTL_MS - 1_000);
        s.fire(5_000 + ACP_ACTIVITY_TTL_MS);
        assert!(has(&s), "the old daemon lapsed idle");

        // Every count lapsed: no promise.
        s.fire(5_000 + 3 * ACP_ACTIVITY_TTL_MS);
        assert!(!has(&s));
    }

    /// cmux#33330: an idle daemon never overwrites a busy one's count.
    #[test]
    fn each_acpmux_daemon_keeps_its_own_count() {
        let mut s = session();
        s.line(&acp_from("/a.sock", 1), 0);
        s.line(&acp_from("/b.sock", 0), 10_000);
        assert_eq!(
            s.reporter.activity().active_sessions,
            1,
            "an idle daemon's line replaced a busy one's"
        );
        s.line(&acp_from("/b.sock", 2), 20_000);
        assert_eq!(s.reporter.activity().active_sessions, 3, "the counts add up");
        // a stops renewing: its count lapses, b's stays.
        s.line(&acp_from("/b.sock", 2), 80_000);
        s.fire(ACP_ACTIVITY_TTL_MS);
        assert_eq!(s.reporter.activity().active_sessions, 2);
        s.fire(80_000 + ACP_ACTIVITY_TTL_MS);
        assert_eq!(s.reporter.activity().active_sessions, 0);
        assert!(!s.acp.known());
    }

    /// cmux#33331: an expiry report already drops `activity-turns`.
    #[test]
    fn the_expiry_report_no_longer_advertises_activity_turns() {
        use super::super::wire::ACTIVITY_TURNS_CAPABILITY;
        let mut s = session();
        let start = s.start(0);
        s.answered(&start[0], &ok(), 0, 0.5);
        for r in s.activity_stream(true, 20_000) {
            s.answered(&r, &ok(), 20_000, 0.5);
        }
        let (r, _) = s.line(&acp(1, Some(5)), 40_000);
        assert_eq!(r.len(), 1);
        let caps = |r: &OpRequest| r.params["daemon"]["capabilities"].clone();
        assert!(
            caps(&r[0]).as_array().unwrap().contains(&json!(ACTIVITY_TURNS_CAPABILITY)),
            "the first acpmux line's report already says the count is known: {}",
            caps(&r[0])
        );
        s.answered(&r[0], &ok(), 40_000, 0.5);
        let r = s.fire(40_000 + ACP_ACTIVITY_TTL_MS);
        assert_eq!(r.len(), 1, "one report for the expiry");
        assert_eq!(r[0].params["activity"]["active_sessions"], 0);
        assert!(
            !caps(&r[0]).as_array().unwrap().contains(&json!(ACTIVITY_TURNS_CAPABILITY)),
            "the expiry report still advertises activity-turns: {}",
            caps(&r[0])
        );
    }

    /// Census `blind_report` `no_turns`: no acpmux for a count lifetime makes 0 known; acpmux
    /// running, an unread probe or a lapsed-busy daemon keeps it unknown.
    #[test]
    fn no_acpmux_process_for_a_count_lifetime_makes_zero_turns_known() {
        use super::super::wire::{ACTIVITY_PHASES_CAPABILITY, ACTIVITY_TURNS_CAPABILITY};
        let has = |s: &Session, c: &str| s.reporter.daemon().capabilities.iter().any(|x| x == c);
        let mut s = session();
        s.activity_stream(true, 0);
        assert!(s.acpmux_running(Some(false), 0).is_empty(), "not yet a whole lifetime");
        assert!(s.acpmux_running(Some(false), ACP_ACTIVITY_TTL_MS - 1).is_empty());
        assert!(!has(&s, ACTIVITY_TURNS_CAPABILITY));
        s.acpmux_running(Some(false), ACP_ACTIVITY_TTL_MS);
        assert!(has(&s, ACTIVITY_TURNS_CAPABILITY), "absent a lifetime: 0 turns known");
        assert!(!has(&s, ACTIVITY_PHASES_CAPABILITY), "no daemon, no phases");
        assert_eq!(s.activity().active_sessions, 0);

        // acpmux starts: unknown again until it reports.
        s.acpmux_running(Some(true), ACP_ACTIVITY_TTL_MS + 30_000);
        assert!(!has(&s, ACTIVITY_TURNS_CAPABILITY));
        // A probe that cannot read is not an absence.
        s.acpmux_running(None, ACP_ACTIVITY_TTL_MS + 60_000);
        assert!(!has(&s, ACTIVITY_TURNS_CAPABILITY));

        // A daemon that lapses busy keeps the count unknown even once acpmux is gone.
        let t = 1_000_000;
        s.line(&acp_from("/a.sock", 1), t);
        assert!(has(&s, ACTIVITY_TURNS_CAPABILITY));
        s.fire(t + ACP_ACTIVITY_TTL_MS);
        assert!(!has(&s, ACTIVITY_TURNS_CAPABILITY));
        s.acpmux_running(Some(false), t + ACP_ACTIVITY_TTL_MS);
        s.acpmux_running(Some(false), t + 3 * ACP_ACTIVITY_TTL_MS);
        assert!(!has(&s, ACTIVITY_TURNS_CAPABILITY), "lapsed busy: never a known 0");

        // Idle daemon exits: lapse, then known 0.
        let mut s = session();
        s.activity_stream(true, 0);
        s.line(&acp_from("/a.sock", 0), 0);
        s.acpmux_running(Some(true), 0);
        s.fire(ACP_ACTIVITY_TTL_MS);
        assert!(!has(&s, ACTIVITY_TURNS_CAPABILITY), "lapsed: unknown at first");
        s.acpmux_running(Some(false), ACP_ACTIVITY_TTL_MS);
        assert!(!has(&s, ACTIVITY_TURNS_CAPABILITY));
        s.acpmux_running(Some(false), 2 * ACP_ACTIVITY_TTL_MS);
        assert!(has(&s, ACTIVITY_TURNS_CAPABILITY), "gone a lifetime: 0 known");
        // Its next line takes over as the count.
        s.line(&acp_from("/a.sock", 2), 2 * ACP_ACTIVITY_TTL_MS + 1);
        assert_eq!(s.activity().active_sessions, 2);
    }

    /// cmux#33573: a lapses busy while b renews 0; a's turn may still run, so no
    /// `activity-turns` until a reports again.
    #[test]
    fn a_busy_daemon_that_lapses_beside_an_idle_one_makes_the_count_unknown() {
        use super::super::wire::ACTIVITY_TURNS_CAPABILITY;
        let mut s = session();
        s.activity_stream(true, 0);
        let turns = |s: &Session| {
            s.reporter.daemon().capabilities.iter().any(|c| c == ACTIVITY_TURNS_CAPABILITY)
        };
        s.line(&acp_from("/a.sock", 1), 0);
        s.line(&acp_from("/b.sock", 0), 0);
        s.line(&acp_from("/b.sock", 0), 60_000);
        assert!(turns(&s));
        s.fire(ACP_ACTIVITY_TTL_MS);
        assert_eq!(s.reporter.activity().active_sessions, 0);
        assert!(!turns(&s), "a busy daemon lapsed: 0 sessions must not be known");
        // b's renewals do not make it known again; a's return does.
        s.line(&acp_from("/b.sock", 0), 120_000);
        assert!(!turns(&s));
        s.line(&acp_from("/a.sock", 0), 130_000);
        assert!(turns(&s), "a reported again");
        // An idle daemon that lapses changes nothing.
        s.line(&acp_from("/a.sock", 0), 140_000);
        s.fire(130_000 + ACP_ACTIVITY_TTL_MS);
        s.fire(140_000 + ACP_ACTIVITY_TTL_MS - 1);
        assert!(turns(&s), "an idle daemon's lapse is not a busy one's");
    }

    fn acp_phases(daemon: &str, phases: &[(&str, u64)]) -> String {
        let turns: Vec<Value> = phases
            .iter()
            .map(
                |(p, since)| json!({"phase": p, "since": since, "processes": 0, "attached": false}),
            )
            .collect();
        json!({"acp_activity": {"turns": phases.len(), "daemon": daemon,
            "phases": {"relayed": false, "turns": turns}}})
        .to_string()
    }

    /// cmux#34298: acpmux phases reach `activity.phases`; `activity-phases` is advertised while
    /// every daemon's count holds; a phase change alone is a report.
    #[test]
    fn acpmux_phases_reach_the_report_and_a_phase_change_is_reported() {
        use super::super::wire::ACTIVITY_PHASES_CAPABILITY;
        let mut s = session();
        // Every report goes and is applied at once.
        let send = |s: &mut Session, mut r: Vec<OpRequest>, now: u64| {
            r.extend(s.fire(now));
            for req in &r {
                s.answered(req, &ok(), now, 0.5);
            }
            r
        };
        let start = s.start(0);
        send(&mut s, start, 0);
        let r = s.activity_stream(true, 0);
        send(&mut s, r, 0);
        let phases_cap = |s: &Session| {
            s.reporter.daemon().capabilities.iter().any(|c| c == ACTIVITY_PHASES_CAPABILITY)
        };
        let r = s.line(&acp_from("/a.sock", 0), 20_000).0;
        send(&mut s, r, 20_000);
        assert!(!phases_cap(&s), "an acpmux that sends no phases");

        let r = s.line(&acp_phases("/a.sock", &[("model-wait", 31_000)]), 31_000).0;
        let r = send(&mut s, r, 31_000);
        assert!(phases_cap(&s));
        assert_eq!(r.len(), 1, "the count changed: one report");
        assert_eq!(
            r[0].params["activity"]["phases"],
            json!({"relayed": false, "turns": [{"phase": "model-wait", "since": 31_000,
                "processes": 0, "attached": false}]})
        );

        // The same count, now running a tool: a report (past the 10 s window).
        let r = s.line(&acp_phases("/a.sock", &[("tool", 45_000)]), 45_000).0;
        let r = send(&mut s, r, 45_000);
        assert_eq!(r.len(), 1, "a phase change is reported");
        assert_eq!(r[0].params["activity"]["phases"]["turns"][0]["phase"], "tool");
        // An unchanged renewal is not.
        let r = s.line(&acp_phases("/a.sock", &[("tool", 45_000)]), 65_000).0;
        assert!(send(&mut s, r, 65_000).is_empty(), "a renewal that changes nothing");

        // A second daemon without phases: the machine's phases are unknown.
        s.line(&acp_from("/b.sock", 0), 70_000);
        assert!(!phases_cap(&s));
        assert!(s.reporter.activity().phases.is_none());
    }

    /// `activity.last_person_prompt_at` (cmux-platform's post-chat warm window) reports a new
    /// prompt at once, even mid-turn; older or other-daemon lines never move it back.
    #[test]
    fn a_persons_prompt_time_reaches_the_report() {
        let mut s = session();
        let send = |s: &mut Session, mut r: Vec<OpRequest>, now: u64| {
            r.extend(s.fire(now));
            for req in &r {
                s.answered(req, &ok(), now, 0.5);
            }
            r
        };
        let start = s.start(0);
        send(&mut s, start, 0);
        let prompted = |turns: u64, at: u64| {
            json!({"acp_activity": {"turns": turns, "daemon": "/a.sock",
                "last_person_prompt_at": at}})
            .to_string()
        };
        let r = s.line(&acp_from("/a.sock", 1), 20_000).0;
        let r = send(&mut s, r, 20_000);
        assert!(r[0].params["activity"].get("last_person_prompt_at").is_none(), "none yet");

        // A person's prompt while a turn runs: the same count, still a report.
        let at = 1_790_000_000_000u64;
        let r = s.line(&prompted(1, at), 40_000).0;
        let r = send(&mut s, r, 40_000);
        assert_eq!(r.len(), 1, "a person's prompt is reported at once");
        assert_eq!(r[0].params["activity"]["last_person_prompt_at"], at);

        // An older time, or a line with none (another daemon), leaves it where it was.
        let r = s.line(&prompted(1, at - 5_000), 60_000).0;
        assert!(send(&mut s, r, 60_000).is_empty(), "an older time changes nothing");
        s.line(&acp_from("/b.sock", 0), 70_000);
        assert_eq!(s.reporter.activity().last_person_prompt_at, Some(at));

        // The turn ends: the report still carries the prompt time.
        let r = s.line(&prompted(0, at), 90_000).0;
        let r = send(&mut s, r, 90_000);
        assert_eq!(r[0].params["activity"]["active_sessions"], 0);
        assert_eq!(r[0].params["activity"]["last_person_prompt_at"], at);
    }

    /// A phases block that mismatches its count or fails to read is dropped, so the Cloud never
    /// reads fewer turns than working sessions.
    #[test]
    fn a_phases_block_that_does_not_match_its_count_is_dropped() {
        let line = |turns: u64, block: Value| json!({"turns": turns, "phases": block});
        let one = json!({"relayed": true, "turns": [{"phase": "tool", "since": 1}]});
        assert_eq!(read_phases(&line(1, one.clone()), 1).map(|p| p.0), Some(true));
        assert!(read_phases(&line(2, one), 2).is_none(), "two at work, one turn");
        let bad = json!({"turns": [{"phase": "", "since": 1}]});
        assert!(read_phases(&line(1, bad), 1).is_none());
        let no_since = json!({"turns": [{"phase": "tool"}]});
        assert!(read_phases(&line(1, no_since), 1).is_none());
        assert!(read_phases(&json!({"turns": 0}), 0).is_none(), "no block");
    }

    /// `activity.workload` rides with `activity-workload` (only with `activity`); only busy/quiet
    /// changes report, not CPU process changes; an unreadable probe withdraws it (reads busy).
    #[test]
    fn the_workload_reaches_the_report_and_only_a_change_of_state_is_reported() {
        use super::super::wire::ACTIVITY_WORKLOAD_CAPABILITY;
        let mut s = session();
        let send = |s: &mut Session, mut r: Vec<OpRequest>, now: u64| {
            r.extend(s.fire(now));
            for req in &r {
                s.answered(req, &ok(), now, 0.5);
            }
            r
        };
        let start = s.start(0);
        send(&mut s, start, 0);
        let cap = |r: &OpRequest| {
            r.params["daemon"]["capabilities"]
                .as_array()
                .unwrap()
                .contains(&json!(ACTIVITY_WORKLOAD_CAPABILITY))
        };
        let busy = |comm: &str, at: u64| Workload {
            busy_processes: vec![comm.into()],
            last_busy_at: Some(at),
            ..Workload::default()
        };
        // Without the activity stream the block rides along, never the capability.
        let r = s.workload(Some(busy("node", 1)), 20_000);
        let r = send(&mut s, r, 20_000);
        assert_eq!(r.len(), 1);
        assert!(!cap(&r[0]));
        assert_eq!(r[0].params["activity"]["workload"]["busy_processes"], 1);
        let r = s.activity_stream(true, 40_000);
        let r = send(&mut s, r, 40_000);
        assert!(cap(&r[0]));
        assert_eq!(r[0].params["activity"]["workload"]["process_names"], json!(["node"]));

        // Another process now uses CPU: still busy, no report.
        assert!(s.workload(Some(busy("cargo", 2)), 60_000).is_empty());
        // Quiet: a report, with the last busy time.
        let quiet = Workload { last_busy_at: Some(2), ..Workload::default() };
        let r = s.workload(Some(quiet.clone()), 80_000);
        let r = send(&mut s, r, 80_000);
        assert_eq!(r.len(), 1);
        assert_eq!(r[0].params["activity"]["workload"]["busy_processes"], 0);
        assert_eq!(r[0].params["activity"]["workload"]["last_busy_at"], 2);
        assert!(s.workload(Some(quiet), 100_000).is_empty(), "nothing changed");
        // A port opens: a report.
        let port =
            Workload { listening_ports: vec![3000], last_busy_at: Some(3), ..Workload::default() };
        let r = s.workload(Some(port), 120_000);
        let r = send(&mut s, r, 120_000);
        assert_eq!(r[0].params["activity"]["workload"]["ports"], json!([3000]));
        // The probe stops reading: the capability and the block go.
        let r = s.workload(None, 140_000);
        let r = send(&mut s, r, 140_000);
        assert_eq!(r.len(), 1);
        assert!(!cap(&r[0]));
        assert!(r[0].params["activity"].get("workload").is_none());
        assert!(s.workload(None, 160_000).is_empty());
    }

    /// A lane's machine.toml window (300 s) rides in activity; only a change reports.
    #[test]
    fn the_idle_window_reaches_the_report_and_only_a_change_is_reported() {
        let mut s = session();
        let send = |s: &mut Session, mut r: Vec<OpRequest>, now: u64| {
            r.extend(s.fire(now));
            for req in &r {
                s.answered(req, &ok(), now, 0.5);
            }
            r
        };
        let start = s.start(0);
        let r = send(&mut s, start, 0);
        assert!(r[0].params["activity"].get("idle_window_seconds").is_none());
        assert!(s.idle_window(None, 10_000).is_empty(), "none declared, none before");
        let r = s.idle_window(Some(300), 20_000);
        let r = send(&mut s, r, 20_000);
        assert_eq!(r.len(), 1);
        assert_eq!(r[0].params["activity"]["idle_window_seconds"], 300);
        assert!(s.idle_window(Some(300), 40_000).is_empty(), "nothing changed");
        // Another report (the workload) still carries it.
        let r = s.workload(Some(Workload::default()), 60_000);
        let r = send(&mut s, r, 60_000);
        assert_eq!(r[0].params["activity"]["idle_window_seconds"], 300);
        // The file no longer declares one: a report without it.
        let r = s.idle_window(None, 80_000);
        let r = send(&mut s, r, 80_000);
        assert_eq!(r.len(), 1);
        assert!(r[0].params["activity"].get("idle_window_seconds").is_none());
    }

    /// Relayed only when every daemon says so; turns from every daemon.
    #[test]
    fn the_machine_phases_join_every_daemon() {
        let mut s = session();
        s.line(&acp_phases("/a.sock", &[("model-wait", 1)]), 0);
        let relayed = json!({"acp_activity": {"turns": 1, "daemon": "/b.sock", "phases":
            {"relayed": true, "turns": [{"phase": "tool", "since": 2}]}}});
        s.line(&relayed.to_string(), 0);
        let phases = s.reporter.activity().phases.clone().unwrap();
        assert_eq!(phases["relayed"], false);
        assert_eq!(phases["turns"].as_array().unwrap().len(), 2);
        assert_eq!(s.reporter.activity().active_sessions, 2);
    }
}
