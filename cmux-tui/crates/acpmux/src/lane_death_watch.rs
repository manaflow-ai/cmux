//! Lane death watch: a session on a peer that died tells the session that started it, once.
//!
//! Leo: "well we just need to move over to using our stuff. start feeling more nih syndrome
//! because we genuinley have good stuff." The fleet found dead lanes with a Python pass every
//! five minutes on one host (leo-workspace `tools/lane_deaths.py`), which read every host's
//! session list, decided which lanes were dead and sent their coordinator a line. Over the week
//! to 2026-11-26 it saw 23 deaths a median 63 minutes after they happened. Each daemon already
//! holds every peer's session rows live (`hub/remote_rows.rs`), and a lane names its starter in
//! its tags, so the starter's own daemon can see the death when the row changes and say so in
//! the starter's chat (`hub/lane_death_watch.rs`).
//!
//! This module is the pure part: whether a row reads dead ([`dead_why`]), who started it
//! ([`parent_of`]), the once-per-death memory ([`Watch`]) and the notice, which names the step
//! the product's recovery decision takes next ([`crate::death_route::route`]). Nothing here
//! reads the hub or a clock.
//!
//! Dead, as `lane_deaths.py` reads it (`lane_failover.is_dead`): the agent stopped
//! (`disconnected`), its turn failed (`failed`), it has been stuck past the grace
//! (`stuckSince`), or its machine has not answered past the grace (`unreachable`, a row
//! `peer_cache::mark_stale` marked). A closed row is never dead. A row that reads alive again
//! ends that death: a later one is told again.
//!
//! Restart intensity (RFD 0181 B8): the watch counts each session's deaths across deaths (a
//! death is a new `since`), over [`WINDOW_MS`]. The [`MAX_DEATHS`]th death in the window is
//! logged on every daemon; with `ACPMUX_RESTART_INTENSITY=1` its notice also tells the starter
//! to take the work over instead of restarting it (`death_route` `Ending::Intensity`).
//! The default comes from the fleet's own record (cmux-cp-1 `lane-deaths.jsonl`, 11-23 to
//! 11-26: 35 deaths of 19 lanes): 3 in 60 min catches the three lanes that looped (one died 8
//! times in 5 h 20 min of account 503s) and no lane that died twice; 2 would catch 5, and 5
//! in 60 min catches none.

use crate::death_route::{Facts, Route};
use serde_json::Value;
use std::collections::HashMap;

/// How long a stuck or unreachable row waits before it reads dead (`lane-deaths.json`
/// `unreachable_minutes`).
pub const GRACE_MS: u64 = 10 * 60 * 1000;
/// How long a machine that does not answer gets to come back before recovery routes its
/// sessions elsewhere (`death_route::Facts::host_grace_seconds`). Longer than [`GRACE_MS`]: a
/// row reads dead at 10 min, and its notice then asks for the machine to be started, not moved
/// off, until this has passed.
pub const HOST_GRACE_MS: u64 = 20 * 60 * 1000;
/// Restarts and successors recovery allows (`lane-deaths.json` `max_restarts`,
/// `max_failovers`).
pub const MAX_RESTARTS: u32 = 2;
pub const MAX_FAILOVERS: u32 = 2;
/// Restart intensity: deaths of one session within [`WINDOW_MS`] that hand it over (module docs).
pub const MAX_DEATHS: u32 = 3;
pub const WINDOW_MS: u64 = 60 * 60 * 1000;
/// A daemon's own link outage: at least this many machines read dead ("its machine does not
/// answer") in one pass, and they are at least half of the machines the pass holds rows for.
/// Machines do not die together; one daemon's links do. 2026-11-28 06:18Z cosmic-gray's links
/// dropped (76 of 144 peers reconnecting, its dialer faulting under load 80) and the watch told
/// four lanes dead whose machines answered `reach` from another host.
pub const OUTAGE_MIN_HOSTS: usize = 4;
/// The provenance kind of the notice.
pub const KIND: &str = "lane_death";
/// Why an `unreachable` row reads dead: what this daemon saw, which cannot tell a down machine
/// from a down route (see [`dead_why`]).
pub const UNREACHABLE_WHY: &str =
    "this daemon has not heard from its machine (the machine or the route to it is down)";
/// Why an `unreachable` row is told when no second route could be read (the probe did not run,
/// timed out, or had no data): its state is unknown, which is not the same as no route answering.
pub const UNKNOWN_WHY: &str = "this daemon has not heard from its machine and could not read it \
over another route (no probe ran or none had data), so whether it is down is unknown";

/// What a second route (a fresh ssh login) read of a machine this daemon's link lost.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SecondRoute {
    /// The machine answered: the link is down, not the machine (degraded). No death is told.
    Answers,
    /// The probe ran and the machine did not answer it: every route is silent, a dead machine.
    Silent,
    /// No probe ran, it timed out, or it had no data. Never read as `Silent`
    /// (a probe with no data must not read as a valid zero).
    Unknown,
}

/// `notices` after each `host_down` one's machine was read over a second route (`probe`):
/// `Answers` drops the notice (its machine is up, degraded), `Silent` keeps it as a death, and
/// `Unknown` keeps it told as unknown ([`UNKNOWN_WHY`]), never as a dead machine.
pub fn second_route_verdict(
    notices: Vec<Notice>,
    mut probe: impl FnMut(&str) -> SecondRoute,
) -> Vec<Notice> {
    notices
        .into_iter()
        .filter_map(|mut n| {
            if !n.dead.host_down {
                return Some(n);
            }
            match probe(&n.host) {
                SecondRoute::Answers => None,
                SecondRoute::Silent => Some(n),
                SecondRoute::Unknown => {
                    n.dead.why = UNKNOWN_WHY;
                    Some(n)
                }
            }
        })
        .collect()
}

/// Why an `unreachable` row's machine reads overloaded, not dead: its last health reading
/// (`health` and `healthAt` of its peer or hub row) had the 1-minute load at or past its cores.
/// 2026-11-30, 19:45Z-23:08Z: five lane VMs at load 92-147 on 32 cores stopped answering
/// heartbeats in time, and their lanes were told "has not heard from its machine": a machine that
/// is starved, not down, and whose fix is to shed work, not to start it again. `None` when the
/// reading is missing or not past its cores, so the notice keeps [`UNREACHABLE_WHY`].
pub fn overloaded_why(health: &Value, health_at_ms: Option<u64>) -> Option<String> {
    let cpus = health.get("cpus").and_then(Value::as_f64).filter(|c| *c > 0.0)?;
    // The 1-minute load: the first of the load averages, or a lone number.
    let load = health.get("load")?;
    let load = load.get(0).and_then(Value::as_f64).or_else(|| load.as_f64())?;
    if load < cpus {
        return None;
    }
    let at = health_at_ms
        .and_then(|ms| chrono::DateTime::from_timestamp_millis(ms as i64))
        .map_or("an unknown time".to_owned(), |t| t.format("%H:%MZ").to_string());
    Some(format!("its machine is overloaded (load {load:.0}/{cpus:.0} at {at}), not answering"))
}

/// The start of a host-wide no-progress death, when a fresh health reading proves that active
/// turns have made no progress for at least `grace_ms`. Missing progress is unknown, never dead.
pub fn no_progress_since(
    health: &Value,
    health_at_ms: u64,
    now_ms: u64,
    health_fresh_ms: u64,
    grace_ms: u64,
) -> Option<u64> {
    if health_at_ms > now_ms
        || now_ms - health_at_ms >= health_fresh_ms
        || health
            .get("progressSessions")
            .and_then(Value::as_u64)
            .is_none_or(|sessions| sessions == 0)
        || health.get("progressAgeMs").and_then(Value::as_u64).is_none_or(|age| age < grace_ms)
        || overloaded_why(health, Some(health_at_ms)).is_some()
    {
        return None;
    }
    let age = health["progressAgeMs"].as_u64()?;
    let since = health_at_ms.saturating_sub(age);
    (since > 0 && now_ms.saturating_sub(since) >= grace_ms).then_some(since)
}

/// The tags that name who started a session, first found wins: the coordinator's parent tag,
/// the spawner, the lane's report target (`hub/lane_reports.rs`).
const PARENT_TAGS: [&str; 3] = ["mux.parent", "spawnedBy", "lane.reportsTo"];

/// Why a row reads dead and since when (ms since the epoch; 0 when the row does not say).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Dead {
    pub why: &'static str,
    pub since_ms: u64,
    /// Its machine does not answer (not the agent).
    pub host_down: bool,
}

/// A time a row carries, in ms: a number below 1e11 is seconds.
fn ms(v: &Value) -> Option<u64> {
    let n = v.as_u64().or_else(|| v.as_f64().map(|f| f as u64))?;
    (n > 0).then_some(if n < 100_000_000_000 { n * 1000 } else { n })
}

pub(crate) fn stalled_turn_since(row: &Value) -> Option<u64> {
    if row["status"] != "running"
        || row["state"] == "stopping"
        || !row["waitingOn"].is_null()
        || !row["stuckSince"].is_null()
        || !row["stuckReason"].is_null()
        || row["pendingPermissions"].as_u64().is_some_and(|count| count > 0)
        || row["stale"] == true
        || !row["turn.wchan"].is_null()
        || !row["turn"]["wchan"].is_null()
    {
        return None;
    }
    let started = ms(&row["turn"]["startedAt"])?;
    let stalled = ms(&row["turn"]["stalledSince"])?;
    (stalled >= started).then_some(stalled)
}

/// Whether `row` (a session summary) reads dead at `now_ms`, and why.
pub fn dead_why(row: &Value, now_ms: u64, grace_ms: u64) -> Option<Dead> {
    let status = row["status"].as_str().unwrap_or_default();
    if status == "closed" {
        return None;
    }
    let past = |since: u64| since > 0 && now_ms.saturating_sub(since) >= grace_ms;
    match status {
        "disconnected" => {
            let since = ms(&row["updatedAt"]).unwrap_or(0);
            return Some(Dead { why: "its agent stopped", since_ms: since, host_down: false });
        }
        "failed" => {
            let since = ms(&row["updatedAt"]).unwrap_or(0);
            return Some(Dead { why: "its turn failed", since_ms: since, host_down: false });
        }
        "unreachable" => {
            let since = ms(&row["lastSeen"]).unwrap_or(0);
            // An `unreachable` row is this daemon's peer link gone stale, not a reading of the
            // machine: a lane VM (2026-11-29 06:2xZ) was up 1d1h with its mesh connected and its
            // carrier answering other hosts while one daemon's watch told its lanes "its machine
            // does not answer". The notice says what was read, and recovery checks which.
            return past(since).then_some(Dead {
                why: UNREACHABLE_WHY,
                since_ms: since,
                host_down: true,
            });
        }
        _ => {}
    }
    let since = ms(&row["stuckSince"])?;
    past(since).then_some(Dead { why: "it is stuck", since_ms: since, host_down: false })
}

/// A tag's text: a string, or `{"value": string}`.
fn tag_text(v: &Value) -> Option<&str> {
    v.as_str().or_else(|| v["value"].as_str()).map(str::trim).filter(|s| !s.is_empty())
}

/// Who started `row`: its parent tags in order, else its `parentId`.
pub fn parent_of(row: &Value) -> Option<String> {
    let tags = &row["tags"];
    PARENT_TAGS
        .iter()
        .find_map(|t| tag_text(&tags[*t]))
        .or_else(|| tag_text(&row["parentId"]))
        .map(str::to_owned)
}

/// One death to tell.
#[derive(Debug, Clone, PartialEq)]
pub struct Notice {
    /// The row's key in this daemon's remote rows.
    pub key: String,
    pub name: String,
    pub host: String,
    /// Who started it, as its tag names it.
    pub parent: String,
    pub dead: Dead,
    /// What recovery does next (`death_route::route` over what the row says).
    pub route: Route,
    /// Its deaths within [`WINDOW_MS`], this one included.
    pub deaths: u32,
    /// Its machine's last reading was overloaded ([`overloaded_why`]): said instead of
    /// `dead.why`. Set by the caller, which holds the machine's health.
    pub overloaded: Option<String>,
}

impl Notice {
    /// The prompt id: the same for every try of this death.
    pub fn prompt_id(&self) -> String {
        format!("lane-death-{}-{}", self.key, self.dead.since_ms)
    }

    /// What the starter is told it died of: overloaded when its machine read so, else `dead.why`.
    pub fn why(&self) -> &str {
        self.overloaded.as_deref().unwrap_or(self.dead.why)
    }

    /// The line the starter reads.
    pub fn text(&self, now_ms: u64) -> String {
        let at = format!("{}/{}", self.host, self.name);
        let ago = if self.dead.since_ms == 0 {
            String::new()
        } else {
            format!(" ({} min ago)", now_ms.saturating_sub(self.dead.since_ms) / 60_000)
        };
        let (tag, verb) = if self.dead.why == UNKNOWN_WHY {
            ("[lane unknown]", "cannot be read")
        } else {
            ("[lane death]", "died")
        };
        format!(
            "{tag} `{at}`, which you started, {verb}: {}{ago}. Its work is yours until it \
is back. Recovery's next step: {}",
            self.why(),
            step_line(&self.route, &at),
        )
    }
}

/// One line for `route`, with the command that runs it.
pub fn step_line(route: &Route, at: &str) -> String {
    match route {
        Route::None => "nothing to do.".into(),
        Route::Wait { why } => format!("wait ({why})."),
        Route::Resume => format!("send it one resume prompt (`acpmux send {at} -`)."),
        Route::FinishMove { to } => format!("finish its move once it reads alive on {to}."),
        Route::Respawn { to, .. } if to.is_empty() => {
            "start it again from its briefs on a healthy host.".into()
        }
        Route::Respawn { to, .. } => format!("start it again from its briefs on {to}."),
        Route::StartHost => "read its machine over another route: if it is down, start it again \
(it resumes in place); if it answers, repair this daemon's route to it, not the machine."
            .into(),
        Route::Move { to, .. } => format!("`acpmux session move {at} --host {to}`."),
        Route::MoveFromCopy { to } => {
            format!("`acpmux session move {at} --from-snapshot --host {to}`.")
        }
        Route::Restart { number } => {
            format!("`acpmux session restart {at}` (restart {number} of {MAX_RESTARTS}).")
        }
        Route::Successor { number, .. } => {
            format!("start a successor (failover {number} of {MAX_FAILOVERS}).")
        }
        Route::Handoff { why, .. } => format!("hand its work over: {why}."),
    }
}

/// What recovery does next for a dead row, from what the row says (`death_route::Facts`; what
/// the row cannot say, such as which hosts have room, stays at its default). `host_grace_ms` is
/// how long a machine that does not answer gets to come back ([`HOST_GRACE_MS`]).
///
/// A row cannot say whether its machine can be started, so a machine that does not answer reads
/// as one: within the grace the starter is told to start it (`Route::StartHost`), the one step
/// that brings the lane back in place. With `host_startable` left false, `death_route` answered
/// `Route::None` there, and the notice said "nothing to do" for a machine that was down.
pub fn route_of(
    key: &str,
    host: &str,
    dead: &Dead,
    now_ms: u64,
    host_grace_ms: u64,
    deaths: u32,
    max_deaths: u32,
) -> Route {
    let dead_seconds =
        if dead.since_ms == 0 { 0.0 } else { now_ms.saturating_sub(dead.since_ms) as f64 / 1000.0 };
    crate::death_route::route(&Facts {
        key: key.into(),
        host: host.into(),
        has_row: true,
        host_down: dead.host_down,
        dead_seconds,
        host_grace_seconds: host_grace_ms as f64 / 1000.0,
        host_startable: dead.host_down,
        max_restarts: MAX_RESTARTS,
        max_failovers: MAX_FAILOVERS,
        deaths_in_window: deaths,
        max_deaths,
        window_seconds: WINDOW_MS as f64 / 1000.0,
        ..Facts::default()
    })
}

/// The deaths told so far: row key to the death's `since_ms`; and each row's deaths within
/// [`WINDOW_MS`], for restart intensity.
///
/// One death lasts while its row reads dead for the same reason: the `since` of the pass that
/// first read it stands, whatever later passes read. A dead row's time can move without a new
/// death (a `disconnected` row's `updatedAt`), and each move was a new prompt id: two lanes on
/// hetzner-2 were told to their starter every minute for 5 h 30 min on 2026-11-28 (649 notices,
/// cosmic-gray), and each move counted as one more death for restart intensity.
///
/// A machine that does not answer is down for this daemon from when this daemon started
/// ([`Watch::born_at`]), not from the `lastSeen` its peer cache kept from the daemon before it.
/// A restart loads every peer's rows `unreachable` with that `lastSeen`, and a daemon that was
/// wedged for hours left them hours old: the first pass, a minute after the start and before the
/// links were back, read every one past the grace. On cosmic-gray 145 of 370 "its machine does
/// not answer" notices from 2026-11-27 19:09Z to 2026-11-28 23:07Z came within 10 min of one of
/// its 12 daemon starts (23:07Z: 19 in one pass, on machines that answered `reach`).
#[derive(Debug, Default)]
pub struct Watch {
    told: HashMap<String, u64>,
    /// The death each row is in: its reason and the `since` first read for it.
    open: HashMap<String, (&'static str, u64)>,
    /// When this daemon started (ms since the epoch; 0: not set, `lastSeen` counts as read).
    born_ms: u64,
    /// Each row's deaths within the window: the death's `since_ms` (counted once) and when it
    /// counts from (`since_ms`, or when first read for a row that does not say).
    deaths: HashMap<String, Vec<(u64, u64)>>,
    /// Deaths in the window that hand a session over; 0 counts and logs only.
    max_deaths: u32,
    /// The last pass read this daemon's own links as down (see [`OUTAGE_MIN_HOSTS`]).
    in_outage: bool,
    /// Set by the pass that entered an outage: (machines down, machines held), taken once.
    outage_edge: Option<(usize, usize)>,
}

impl Watch {
    /// A watch whose `max_deaths`th death in the window hands over (0: counts only).
    pub fn new(max_deaths: u32) -> Self {
        Self { max_deaths, ..Self::default() }
    }

    /// The watch of a daemon that started at `born_ms`: a machine reads down past the grace only
    /// once it has not answered for the grace since then (type docs).
    pub fn born_at(mut self, born_ms: u64) -> Self {
        self.born_ms = born_ms;
        self
    }

    /// `row`'s death at `now_ms`, if it reads dead to this daemon: a machine down for less than
    /// the grace of this daemon's own life is not yet; a death goes on with its first `since`.
    fn dead_now(&self, key: &str, row: &Value, now_ms: u64, grace_ms: u64) -> Option<Dead> {
        let mut dead = dead_why(row, now_ms, grace_ms)?;
        if dead.host_down
            && self.born_ms > 0
            && now_ms.saturating_sub(dead.since_ms.max(self.born_ms)) < grace_ms
        {
            return None;
        }
        if let Some((why, since)) = self.open.get(key)
            && *why == dead.why
        {
            dead.since_ms = *since;
        }
        Some(dead)
    }

    /// Counts the death `dead` of `key` once and answers its deaths within the window.
    fn count(&mut self, key: &str, dead: &Dead, now_ms: u64) -> u32 {
        let times = self.deaths.entry(key.to_owned()).or_default();
        if !times.iter().any(|(since, _)| *since == dead.since_ms) {
            let at = if dead.since_ms == 0 { now_ms } else { dead.since_ms };
            times.push((dead.since_ms, at));
        }
        times.iter().filter(|(_, at)| now_ms.saturating_sub(*at) < WINDOW_MS).count() as u32
    }

    /// One pass over `rows` (`(key, host, summary)`): a notice for each row that reads dead,
    /// names a starter `is_local` accepts and was not told for this death. A row that reads
    /// alive or is gone is forgotten, so its next death is told again.
    ///
    /// An `unreachable` row is only this daemon's direct link gone quiet, so its machine reads
    /// down only once every other route is silent too: a host `answers_elsewhere` names (its
    /// link closed because nothing used it, or the mesh hub heard its heartbeat lately) is not
    /// down, nor is one another row of this pass reads alive (a peer daemon that still hears
    /// it). 2026-11-30: cosmic-gray told lanes on three lane VMs dead ("has not
    /// heard from its machine") that `lane_failover` then found alive by another route.
    pub fn pass<'a>(
        &mut self,
        rows: impl IntoIterator<Item = (&'a str, &'a str, &'a Value)>,
        now_ms: u64,
        grace_ms: u64,
        mut is_local: impl FnMut(&str) -> bool,
        mut answers_elsewhere: impl FnMut(&str) -> bool,
    ) -> Vec<Notice> {
        let rows: Vec<(&str, &str, &Value)> = rows.into_iter().collect();
        // The peer-daemon route: a host any row of which reads other than `unreachable` answers.
        let heard: std::collections::HashSet<&str> = rows
            .iter()
            .filter(|(_, _, row)| row["status"].as_str() != Some("unreachable"))
            .map(|(_, host, _)| *host)
            .collect();
        let mut elsewhere: HashMap<&str, bool> = HashMap::new();
        let mut answers = |host: &'a str| {
            heard.contains(host)
                || *elsewhere.entry(host).or_insert_with(|| answers_elsewhere(host))
        };
        // The second, independent read: machines that fail together are one daemon's links, not
        // that many dead machines. Their rows are not told as deaths; the caller says so once
        // ([`Watch::outage_began`]) and the rows read alive again when the links return.
        let mut held = std::collections::HashSet::new();
        let mut down = std::collections::HashSet::new();
        for (key, host, row) in &rows {
            held.insert(*host);
            if self.dead_now(key, row, now_ms, grace_ms).is_some_and(|d| d.host_down)
                && !answers(host)
            {
                down.insert(*host);
            }
        }
        let outage = (down.len() >= OUTAGE_MIN_HOSTS && down.len() * 2 >= held.len())
            .then_some((down.len(), held.len()));
        self.outage_edge = if self.in_outage { None } else { outage };
        self.in_outage = outage.is_some();
        let mut seen = HashMap::new();
        let mut open = HashMap::new();
        let mut out = Vec::new();
        for (key, host, row) in rows {
            let Some(dead) = self.dead_now(key, row, now_ms, grace_ms) else { continue };
            open.insert(key.to_owned(), (dead.why, dead.since_ms));
            if dead.host_down && (outage.is_some() || answers(host)) {
                continue;
            }
            let Some(parent) = parent_of(row).filter(|p| is_local(p)) else { continue };
            seen.insert(key.to_owned(), dead.since_ms);
            let deaths = self.count(key, &dead, now_ms);
            if self.told.get(key) == Some(&dead.since_ms) {
                continue;
            }
            let name = row["name"].as_str().unwrap_or(key).to_owned();
            let route = route_of(key, host, &dead, now_ms, HOST_GRACE_MS, deaths, self.max_deaths);
            out.push(Notice {
                key: key.into(),
                name,
                host: host.into(),
                parent,
                dead,
                route,
                deaths,
                overloaded: None,
            });
        }
        // What is still dead keeps its mark; a notice not yet sent is marked by `told`. A row
        // that lived again ends its death; its death times stay until they leave the window.
        self.told.retain(|k, _| seen.contains_key(k));
        // A row that read alive, or is gone, ends its death; one still dead keeps its `since`.
        self.open = open;
        self.deaths.retain(|_, v| {
            v.retain(|(_, at)| now_ms.saturating_sub(*at) < WINDOW_MS);
            !v.is_empty()
        });
        out
    }

    /// (machines down, machines held) once, by the pass that read this daemon's own links as
    /// down; None while that goes on and when it is not so.
    pub fn outage_began(&mut self) -> Option<(usize, usize)> {
        self.outage_edge.take()
    }

    /// When the next row of `rows` comes to read dead with no change of its own: the first
    /// `lastSeen` or `stuckSince` grace still to end (ms since the epoch).
    pub fn next_due<'a>(
        &self,
        rows: impl IntoIterator<Item = &'a Value>,
        now_ms: u64,
        grace_ms: u64,
    ) -> Option<u64> {
        let due = |since: Option<u64>| {
            let at = since?.checked_add(grace_ms)?;
            (at > now_ms).then_some(at)
        };
        rows.into_iter()
            .filter_map(|row| match row["status"].as_str().unwrap_or_default() {
                // Read dead at once (`dead_why`), or never.
                "closed" | "disconnected" | "failed" => None,
                // Down past the grace of this daemon's own life too (`dead_now`).
                "unreachable" => due(ms(&row["lastSeen"]).map(|since| since.max(self.born_ms))),
                _ => due(ms(&row["stuckSince"])),
            })
            .min()
    }

    /// `notice` reached its starter: it is not told again for this death.
    pub fn told(&mut self, notice: &Notice) {
        self.told.insert(notice.key.clone(), notice.dead.since_ms);
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "lane_death_watch_tests.rs"]
mod tests;
