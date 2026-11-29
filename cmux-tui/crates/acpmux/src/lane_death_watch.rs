//! Lane death watch: a session on a peer that died tells the session that started it, once.
//!
//! Leo: "well we just need to move over to using our stuff. start feeling more nih syndrome
//! because we genuinley have good-ass shit." The fleet found dead lanes with a Python pass every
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
/// Why an `unreachable` row reads dead: what this daemon saw, which cannot tell a down machine
/// from a down route (see [`dead_why`]).
pub const UNREACHABLE_WHY: &str =
    "this daemon has not heard from its machine (the machine or the route to it is down)";
/// The provenance kind of the notice.
pub const KIND: &str = "lane_death";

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
            // machine: fs-agent-lane-19 (2026-11-29 06:2xZ) was up 1d1h with its mesh connected and
            // its carrier answering other hosts while cosmic-gray's watch told its lanes "its
            // machine does not answer". The notice says what was read, and recovery checks which.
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
}

impl Notice {
    /// The prompt id: the same for every try of this death.
    pub fn prompt_id(&self) -> String {
        format!("lane-death-{}-{}", self.key, self.dead.since_ms)
    }

    /// The line the starter reads.
    pub fn text(&self, now_ms: u64) -> String {
        let at = format!("{}/{}", self.host, self.name);
        let ago = if self.dead.since_ms == 0 {
            String::new()
        } else {
            format!(" ({} min ago)", now_ms.saturating_sub(self.dead.since_ms) / 60_000)
        };
        format!(
            "[lane death] `{at}`, which you started, died: {}{ago}. Its work is yours until it \
is back. Recovery's next step: {}",
            self.dead.why,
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
    /// alive or is gone is forgotten, so its next death is told again. A host `idle_closed`
    /// names (its link closed because nothing used it) is not down: its rows read
    /// `unreachable` until the next use dials it, so they are not a dead machine.
    pub fn pass<'a>(
        &mut self,
        rows: impl IntoIterator<Item = (&'a str, &'a str, &'a Value)>,
        now_ms: u64,
        grace_ms: u64,
        mut is_local: impl FnMut(&str) -> bool,
        mut idle_closed: impl FnMut(&str) -> bool,
    ) -> Vec<Notice> {
        let rows: Vec<(&str, &str, &Value)> = rows.into_iter().collect();
        // The second, independent read: machines that fail together are one daemon's links, not
        // that many dead machines. Their rows are not told as deaths; the caller says so once
        // ([`Watch::outage_began`]) and the rows read alive again when the links return.
        let mut held = std::collections::HashSet::new();
        let mut down = std::collections::HashSet::new();
        for (key, host, row) in &rows {
            held.insert(*host);
            if self.dead_now(key, row, now_ms, grace_ms).is_some_and(|d| d.host_down)
                && !idle_closed(host)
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
            if dead.host_down && (outage.is_some() || idle_closed(host)) {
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

    /// `notice` reached its starter: it is not told again for this death.
    pub fn told(&mut self, notice: &Notice) {
        self.told.insert(notice.key.clone(), notice.dead.since_ms);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const NOW: u64 = 1_800_000_000_000;
    const MIN: u64 = 60_000;

    #[test]
    fn dead_reads_like_lane_deaths() {
        let gone = json!({"status": "disconnected", "updatedAt": NOW - MIN});
        assert_eq!(dead_why(&gone, NOW, GRACE_MS).unwrap().why, "its agent stopped");
        assert!(dead_why(&json!({"status": "failed"}), NOW, GRACE_MS).is_some());
        assert!(dead_why(&json!({"status": "closed", "stuckSince": 1}), NOW, GRACE_MS).is_none());
        assert!(dead_why(&json!({"status": "idle"}), NOW, GRACE_MS).is_none());
        // Unreachable and stuck wait out the grace; seconds read as seconds.
        let away = |ago| json!({"status": "unreachable", "lastSeen": NOW - ago});
        assert!(dead_why(&away(5 * MIN), NOW, GRACE_MS).is_none());
        let d = dead_why(&away(11 * MIN), NOW, GRACE_MS).unwrap();
        assert!(d.host_down);
        let stuck = json!({"status": "running", "stuckSince": (NOW - 12 * MIN) / 1000});
        assert_eq!(dead_why(&stuck, NOW, GRACE_MS).unwrap().why, "it is stuck");
        assert!(dead_why(&json!({"status": "unreachable"}), NOW, GRACE_MS).is_none());
    }

    #[test]
    fn parent_is_the_first_tag_then_parent_id() {
        let row = json!({"tags": {"spawnedBy": {"value": "coord"}, "lane.reportsTo": "x"}});
        assert_eq!(parent_of(&row).as_deref(), Some("coord"));
        let row = json!({"tags": {"mux.parent": " ", "lane.reportsTo": "lead"}});
        assert_eq!(parent_of(&row).as_deref(), Some("lead"));
        assert_eq!(parent_of(&json!({"parentId": "p1"})).as_deref(), Some("p1"));
        assert_eq!(parent_of(&json!({"tags": {}})), None);
    }

    #[test]
    fn a_death_is_told_once_and_again_after_it_lived() {
        let dead = json!({"name": "lane-a", "status": "disconnected", "updatedAt": NOW - MIN,
                          "tags": {"spawnedBy": "coord"}});
        let alive = json!({"name": "lane-a", "status": "idle", "tags": {"spawnedBy": "coord"}});
        let mut w = Watch::default();
        let n = w.pass([("k", "vm-1", &dead)], NOW, GRACE_MS, |p| p == "coord", |_| false);
        assert_eq!(n.len(), 1);
        assert_eq!(n[0].route, Route::Restart { number: 1 });
        assert!(n[0].text(NOW).contains("`acpmux session restart vm-1/lane-a`"));
        // Not sent: told again next pass. Sent: quiet.
        assert_eq!(w.pass([("k", "vm-1", &dead)], NOW, GRACE_MS, |_| true, |_| false).len(), 1);
        w.told(&n[0]);
        assert!(w.pass([("k", "vm-1", &dead)], NOW, GRACE_MS, |_| true, |_| false).is_empty());
        // Alive, then dead again: a new death.
        assert!(w.pass([("k", "vm-1", &alive)], NOW, GRACE_MS, |_| true, |_| false).is_empty());
        assert_eq!(w.pass([("k", "vm-1", &dead)], NOW, GRACE_MS, |_| true, |_| false).len(), 1);
    }

    #[test]
    fn the_third_death_in_an_hour_hands_over_instead_of_restarting() {
        let dead = |at: u64| {
            json!({"name": "lane-a", "status": "disconnected",
            "updatedAt": at, "tags": {"spawnedBy": "coord"}})
        };
        let alive = json!({"name": "lane-a", "status": "idle", "tags": {"spawnedBy": "coord"}});
        // Three deaths 20 min apart; each lives again in between.
        let run = |w: &mut Watch| {
            let mut out = Vec::new();
            for i in 0..3u64 {
                let at = NOW + i * 20 * MIN;
                let n = w.pass([("k", "vm-1", &dead(at))], at + MIN, GRACE_MS, |_| true, |_| false);
                w.told(&n[0]);
                out.push((n[0].deaths, n[0].route.clone()));
                // The same death read on later passes is not a second one.
                assert!(
                    w.pass([("k", "vm-1", &dead(at))], at + 2 * MIN, GRACE_MS, |_| true, |_| false)
                        .is_empty()
                );
                assert!(
                    w.pass([("k", "vm-1", &alive)], at + 3 * MIN, GRACE_MS, |_| true, |_| false)
                        .is_empty()
                );
            }
            out
        };
        let on = run(&mut Watch::new(MAX_DEATHS));
        assert_eq!(on[0], (1, Route::Restart { number: 1 }));
        assert_eq!(on[1], (2, Route::Restart { number: 1 }));
        let (deaths, last) = &on[2];
        assert_eq!(*deaths, 3);
        let Route::Handoff { why, after } = last else { panic!("{last:?}") };
        assert_eq!(*after, crate::death_route::Ending::Intensity);
        assert!(why.contains("died 3 times in 60 min"), "{why}");
        assert!(step_line(last, "vm-1/lane-a").starts_with("hand its work over: it died 3"));
        // Off (the default): counted the same, restarted as before.
        let off = run(&mut Watch::new(0));
        assert_eq!(off[2], (3, Route::Restart { number: 1 }));
    }

    #[test]
    fn deaths_past_the_window_are_forgotten() {
        let dead = |at: u64| {
            json!({"status": "failed", "updatedAt": at,
            "tags": {"spawnedBy": "coord"}})
        };
        let alive = json!({"status": "idle", "tags": {"spawnedBy": "coord"}});
        let mut w = Watch::new(MAX_DEATHS);
        // A death every 40 min: never 3 within 60 min.
        for i in 0..6u64 {
            let at = NOW + i * 40 * MIN;
            let n = w.pass([("k", "vm-1", &dead(at))], at + MIN, GRACE_MS, |_| true, |_| false);
            assert!(n[0].deaths <= 2, "{}", n[0].deaths);
            assert_eq!(n[0].route, Route::Restart { number: 1 });
            w.told(&n[0]);
            w.pass([("k", "vm-1", &alive)], at + 2 * MIN, GRACE_MS, |_| true, |_| false);
        }
        // A day later nothing of it is kept.
        w.pass(std::iter::empty(), NOW + 24 * 60 * MIN, GRACE_MS, |_| true, |_| false);
        assert!(w.deaths.is_empty());
    }

    #[test]
    fn a_starter_on_another_machine_is_not_told_here() {
        let dead = json!({"status": "failed", "tags": {"spawnedBy": "elsewhere"}});
        let mut w = Watch::default();
        assert!(
            w.pass([("k", "vm-1", &dead)], NOW, GRACE_MS, |p| p == "coord", |_| false).is_empty()
        );
        let orphan = json!({"status": "failed"});
        assert!(w.pass([("k", "vm-1", &orphan)], NOW, GRACE_MS, |_| true, |_| false).is_empty());
    }

    /// A link this daemon closed because nothing used it (`peer_demand.rs` `idle_ended`) leaves
    /// the peer's rows `unreachable` until the next use dials it again. That machine is fine:
    /// its lanes are not told dead, ten minutes after every idle close (chief-subagents-2,
    /// 2026-11-27: six false deaths in four hours). A real outage, and a lane that died before
    /// the link went idle, are still told.
    #[test]
    fn an_idle_closed_link_is_not_a_dead_machine() {
        let away = json!({"name": "lane-a", "status": "unreachable", "lastSeen": NOW - 11 * MIN,
                          "tags": {"spawnedBy": "coord"}});
        let failed = json!({"name": "lane-b", "status": "failed", "tags": {"spawnedBy": "coord"}});
        let mut w = Watch::default();
        let idle = |h: &str| h == "vm-1";
        assert!(w.pass([("k", "vm-1", &away)], NOW, GRACE_MS, |_| true, idle).is_empty());
        assert_eq!(w.pass([("k2", "vm-1", &failed)], NOW, GRACE_MS, |_| true, idle).len(), 1);
        // The same row on a machine whose link dropped on its own is a dead machine.
        assert_eq!(w.pass([("k", "vm-2", &away)], NOW, GRACE_MS, |_| true, idle).len(), 1);
    }

    /// 2026-11-28 06:18Z: a daemon whose own links dropped told four lanes on answering
    /// machines dead. Machines that fail together are one outage, said once; one machine down
    /// alone is still a dead machine.
    #[test]
    fn many_machines_down_at_once_are_one_outage_not_many_deaths() {
        let away = |h: &str| {
            json!({"name": format!("lane-{h}"), "status": "unreachable", "lastSeen": NOW - 11 * MIN,
                   "tags": {"spawnedBy": "coord"}})
        };
        let up = json!({"name": "lane-up", "status": "idle", "tags": {"spawnedBy": "coord"}});
        let hosts = ["vm-1", "vm-2", "vm-3", "vm-4"];
        let rows: Vec<(String, Value)> = hosts.iter().map(|h| (h.to_string(), away(h))).collect();
        let mut w = Watch::default();
        let pass = |w: &mut Watch, rows: &[(String, Value)], extra: &Value| {
            let mut all: Vec<(&str, &str, &Value)> =
                rows.iter().map(|(h, v)| (h.as_str(), h.as_str(), v)).collect();
            all.push(("ok-key", "vm-ok", extra));
            w.pass(all, NOW, GRACE_MS, |_| true, |_| false)
        };
        assert!(pass(&mut w, &rows, &up).is_empty(), "no death told");
        assert_eq!(w.outage_began(), Some((4, 5)));
        assert!(pass(&mut w, &rows, &up).is_empty());
        assert_eq!(w.outage_began(), None, "said once while it lasts");
        // Three machines down of five is not enough; neither is half of a crowd.
        let mut w = Watch::default();
        assert_eq!(pass(&mut w, &rows[..3], &up).len(), 3);
        assert_eq!(w.outage_began(), None);
        // Four down among many that answer is four dead machines.
        let many: Vec<(String, Value)> =
            (0..20).map(|i| (format!("ok-{i}"), up.clone())).chain(rows.iter().cloned()).collect();
        let mut w = Watch::default();
        assert_eq!(pass(&mut w, &many, &up).len(), 4);
        assert_eq!(w.outage_began(), None);
        // The links return: a machine still down after the outage is told.
        let mut w = Watch::default();
        assert!(pass(&mut w, &rows, &up).is_empty());
        assert_eq!(pass(&mut w, &rows[..1], &up).len(), 1);
        assert_eq!(w.outage_began(), None);
    }

    /// cosmic-gray 2026-11-28 23:06Z: a daemon that started after one wedged for 14 h loaded
    /// every peer's rows `unreachable` with a `lastSeen` hours old, and its first pass, before
    /// the links were back, told 19 lanes on answering machines dead. A machine is down for a
    /// daemon from when it started; one still down a grace later is told.
    #[test]
    fn a_restart_does_not_read_its_cached_rows_as_dead_machines() {
        let away = json!({"name": "lane-a", "status": "unreachable", "lastSeen": NOW - 14 * 60 * MIN,
                          "tags": {"spawnedBy": "coord"}});
        let failed = json!({"name": "lane-b", "status": "failed", "updatedAt": NOW - 60 * MIN,
                            "tags": {"spawnedBy": "coord"}});
        let mut w = Watch::default().born_at(NOW - MIN);
        let rows = |w: &mut Watch, at: u64| {
            w.pass(
                [("k", "vm-1", &away), ("k2", "vm-2", &failed)],
                at,
                GRACE_MS,
                |_| true,
                |_| false,
            )
        };
        // A minute after the start: the agent that failed is told, the machine is not yet.
        let n = rows(&mut w, NOW);
        assert_eq!(n.iter().map(|n| n.key.as_str()).collect::<Vec<_>>(), ["k2"]);
        w.told(&n[0]);
        assert!(rows(&mut w, NOW + 8 * MIN).is_empty());
        // Still down a grace after the start: a dead machine, with its real `lastSeen`.
        let n = rows(&mut w, NOW + 9 * MIN);
        assert_eq!(n.len(), 1);
        assert_eq!(n[0].dead.since_ms, NOW - 14 * 60 * MIN);
        assert!(n[0].dead.host_down);
        // A watch with no start set reads `lastSeen` as before.
        assert_eq!(
            Watch::default().pass([("k", "vm-1", &away)], NOW, GRACE_MS, |_| true, |_| false).len(),
            1
        );
    }

    /// hetzner-2 2026-11-28 02:28Z to 07:57Z: two `disconnected` lanes whose `updatedAt` moved
    /// were told to their starter every minute (649 notices). A row that stays dead is one death,
    /// told once and counted once; it lives again and dies again for a second.
    #[test]
    fn a_dead_row_whose_time_moves_is_one_death() {
        let dead = |at: u64| {
            json!({"name": "lane-a", "status": "disconnected", "updatedAt": at,
                   "tags": {"spawnedBy": "coord"}})
        };
        let alive = json!({"name": "lane-a", "status": "idle", "tags": {"spawnedBy": "coord"}});
        let mut w = Watch::new(MAX_DEATHS);
        let n = w.pass([("k", "vm-1", &dead(NOW))], NOW, GRACE_MS, |_| true, |_| false);
        assert_eq!(n.len(), 1);
        w.told(&n[0]);
        for i in 1..10u64 {
            let at = NOW + i * MIN;
            let again = w.pass([("k", "vm-1", &dead(at))], at, GRACE_MS, |_| true, |_| false);
            assert!(again.is_empty(), "pass {i}: {again:?}");
        }
        // Not yet told: the retry carries the first `since`, so its prompt id is the same.
        let mut w2 = Watch::new(MAX_DEATHS);
        let first = w2.pass([("k", "vm-1", &dead(NOW))], NOW, GRACE_MS, |_| true, |_| false);
        let retry =
            w2.pass([("k", "vm-1", &dead(NOW + MIN))], NOW + MIN, GRACE_MS, |_| true, |_| false);
        assert_eq!(first[0].prompt_id(), retry[0].prompt_id());
        assert_eq!(retry[0].deaths, 1, "one death, not one a move");
        // Alive, then dead again: the second death is told.
        assert!(
            w.pass([("k", "vm-1", &alive)], NOW + 11 * MIN, GRACE_MS, |_| true, |_| false)
                .is_empty()
        );
        let n = w.pass(
            [("k", "vm-1", &dead(NOW + 12 * MIN))],
            NOW + 12 * MIN,
            GRACE_MS,
            |_| true,
            |_| false,
        );
        assert_eq!(n.len(), 1);
        assert_eq!(n[0].deaths, 2);
    }

    #[test]
    fn a_machine_down_within_the_grace_asks_it_to_start() {
        let dead = Dead { why: UNREACHABLE_WHY, since_ms: NOW - 11 * MIN, host_down: true };
        // Past the 10 min watch grace but within the 20 min host grace recovery uses.
        let r = route_of("k", "vm-1", &dead, NOW, 20 * MIN, 1, MAX_DEATHS);
        // `route_of` reads a down host as startable (#61428), so within the grace the starter
        // is told to start it, not "nothing to do"; #61325 had expected `Route::None` for the
        // code before #61428, and the two merged into a red.
        assert_eq!(r, Route::StartHost);
    }

    #[test]
    fn an_unreachable_row_does_not_say_its_machine_is_down() {
        let row = serde_json::json!({"status": "unreachable", "lastSeen": NOW - 11 * MIN});
        let dead = dead_why(&row, NOW, GRACE_MS).expect("past the grace");
        assert!(dead.host_down);
        assert!(!dead.why.contains("does not answer"), "{}", dead.why);
        assert!(dead.why.contains("route"), "{}", dead.why);
        let step = step_line(&Route::StartHost, "vm-1/lane");
        assert!(step.contains("repair") && step.contains("route"), "{step}");
    }
}
