//! Bench (off unless CMUX_LIST_SYNC_BENCH=1): a phone reading a busy Mac's list, before
//! (`list-workspaces-page-v1`: 64 KiB pages one after another, what the phone does today) and
//! after (`workspace-list-sync-v1`: the order with the first rows in one reply, rows by id with
//! an adaptive window, `since` for what changed), on the real daemon with 1,500 workspaces and
//! 3,500 terminal tabs, while the Mac changes 20 (then 8) times a second (renames; one in twenty a
//! new workspace, one in twenty a close).
//!
//! The link is simulated, the daemon is not: each request costs its real time in the daemon,
//! plus half a round trip each way and its bytes at the link's rate, one line at a time each
//! way (the daemon answers a connection's lines in order). The Mac's changes land on the
//! simulated clock. Profiles: direct (5 ms, 200 Mbit/s), cellular (60 ms, 8 Mbit/s), relay
//! (300 ms, 1.5 Mbit/s). Cases: cold (nothing held) and warm (the list held, then 30 s away
//! while the Mac changed). Prints LIST-SYNC-BENCH lines: time to the first rows, time to the
//! whole list, bytes down and up, replies; and writes them to
//! $FAST_CHECKS_OUT/list-sync-bench.txt when that is set.
//!
//! The "after" client mirrors the phone's `WorkspaceListLoad` and `WorkspaceSync.syncList`
//! (cmux-next-ios CmuxMobileLive) and checks its list against the daemon's whole tree at the end.
//!
//! CMUX_LIST_SYNC_BENCH=1 cargo test -p cmux-tui-core --release --lib -- list_sync_bench --nocapture

use super::super::tests::captured_writer;
use super::*;
use crate::SurfaceOptions;
use crate::server::remote_relay::MuxRemoteRelayTestExt;
use std::collections::{BTreeMap, HashSet};

const WORKSPACES: usize = 1_500;
const TABS: usize = 3_500;
/// The Mac's change rates the bench runs (CMUX_LIST_SYNC_BENCH_RATES=20,8 by default).
const CHANGES_PER_SECOND: [f64; 2] = [20.0, 8.0];
const AWAY_SECONDS: f64 = 30.0;

#[derive(Clone, Copy)]
struct Profile {
    name: &'static str,
    rtt: f64,
    bits_per_second: f64,
}

const PROFILES: [Profile; 3] = [
    Profile { name: "direct", rtt: 0.005, bits_per_second: 200e6 },
    Profile { name: "cellular", rtt: 0.060, bits_per_second: 8e6 },
    Profile { name: "relay", rtt: 0.300, bits_per_second: 1.5e6 },
];

/// The Mac's changes on the simulated clock.
struct Churn {
    per_second: f64,
    next_at: f64,
    count: u64,
    rng: u64,
}

impl Churn {
    fn new(seed: u64, per_second: f64, now: f64) -> Self {
        Self { per_second, next_at: now, count: 0, rng: seed | 1 }
    }

    fn random(&mut self) -> u64 {
        self.rng ^= self.rng << 13;
        self.rng ^= self.rng >> 7;
        self.rng ^= self.rng << 17;
        self.rng
    }

    /// Lands every change due by `now`.
    fn until(&mut self, mux: &Arc<Mux>, now: f64) {
        while self.next_at <= now {
            self.next_at += 1.0 / self.per_second;
            self.count += 1;
            let ids =
                mux.with_state(|state| state.workspaces.iter().map(|ws| ws.id).collect::<Vec<_>>());
            if ids.is_empty() {
                continue;
            }
            let pick = ids[(self.random() % ids.len() as u64) as usize];
            match self.count % 20 {
                0 => {
                    mux.new_workspace(Some(format!("New {}", self.count)), Some((80, 24))).unwrap();
                }
                10 => {
                    mux.close_workspace(pick);
                }
                _ => {
                    mux.rename_workspace(
                        pick,
                        format!("Agent step {} on a long task title", self.count),
                    );
                }
            }
        }
    }
}

/// One phone line on the simulated link.
struct Link {
    profile: Profile,
    mux: Arc<Mux>,
    client: u64,
    server_free: f64,
    down_free: f64,
    up_free: f64,
    bytes_down: usize,
    bytes_up: usize,
    replies: usize,
    /// The daemon's own time on this link's requests.
    server: f64,
}

impl Link {
    fn new(mux: &Arc<Mux>, profile: Profile, now: f64) -> Self {
        Self {
            profile,
            mux: mux.clone(),
            client: mux.local_test_client(0),
            server_free: now,
            down_free: now,
            up_free: now,
            bytes_down: 0,
            bytes_up: 0,
            replies: 0,
            server: 0.0,
        }
    }

    fn transmit(&self, bytes: usize) -> f64 {
        bytes as f64 * 8.0 / self.profile.bits_per_second
    }

    /// Sends `request` at `now`: the daemon answers it after the lines before it, with the
    /// Mac's changes landed up to then. Returns when the reply's last byte reaches the phone.
    fn send(&mut self, churn: &mut Churn, now: f64, request: Value) -> (f64, Value) {
        let line = request.to_string();
        self.bytes_up += line.len() + 1;
        let up_start = now.max(self.up_free);
        self.up_free = up_start + self.transmit(line.len() + 1);
        let arrives = self.up_free + self.profile.rtt / 2.0;
        let start = arrives.max(self.server_free);
        churn.until(&self.mux, start);
        let command: Command = serde_json::from_value(request).unwrap();
        let (writer, _) = captured_writer();
        let began = Instant::now();
        let reply = handle_command(&self.mux, self.client, command, &writer).unwrap();
        let text = reply.to_string();
        self.server += began.elapsed().as_secs_f64();
        self.server_free = start + began.elapsed().as_secs_f64();
        let down_start = self.server_free.max(self.down_free);
        self.down_free = down_start + self.transmit(text.len() + 1);
        self.bytes_down += text.len() + 1;
        self.replies += 1;
        (self.down_free + self.profile.rtt / 2.0, reply)
    }
}

struct Run {
    first_rows: f64,
    whole: f64,
    bytes_down: usize,
    bytes_up: usize,
    replies: usize,
    server: f64,
}

/// `known` with a limit, then each page from its `next`, one at a time: the read before
/// `workspace-list-sync-v1`, and its cold read now. The list it ends with, held at the cursor the
/// first page carried (read before its rows), is the next read's seed.
fn pages(link: &mut Link, churn: &mut Churn, start: f64) -> (Run, Load) {
    let mut now = start;
    let mut first_rows = None;
    let mut after = None::<u64>;
    let mut rows = 0;
    let mut held = Load::default();
    let mut cursor = None;
    let mut read = Vec::new();
    loop {
        let mut request = json!({"cmd": "list-workspaces", "known": {}, "limit": 100_000});
        if let Some(after) = after {
            request = json!({"cmd": "list-workspaces", "limit": 100_000, "after": after});
        }
        let (at, reply) = link.send(churn, now, request);
        now = at;
        rows += reply["workspaces"].as_array().map_or(0, Vec::len);
        if after.is_none() {
            cursor =
                reply["epoch"].as_str().zip(reply["seq"].as_u64()).map(|(e, s)| (e.to_string(), s));
        }
        read.extend(reply["workspaces"].as_array().into_iter().flatten().cloned());
        first_rows.get_or_insert(now);
        match reply.get("next").and_then(Value::as_u64) {
            Some(next) => after = Some(next),
            None => break,
        }
    }
    assert!(rows > 0);
    if let Some((epoch, seq)) = cursor {
        held.epoch = Some(epoch.clone());
        held.cursor = Some((epoch, seq));
        held.order_seq = Some(seq);
        let mut seen = HashSet::new();
        for row in read {
            let Some(id) = row["id"].as_u64() else { continue };
            if seen.insert(id) {
                held.order.push(id);
                held.rows.insert(id, (seq, row));
            }
        }
        held.settled = true;
    }
    let run = Run {
        first_rows: first_rows.unwrap() - start,
        whole: now - start,
        bytes_down: link.bytes_down,
        bytes_up: link.bytes_up,
        replies: link.replies,
        server: link.server,
    };
    (run, held)
}

/// The phone's `WorkspaceListLoad`, as the bench needs it.
#[derive(Clone, Default)]
struct Load {
    epoch: Option<String>,
    cursor: Option<(String, u64)>,
    order: Vec<u64>,
    order_seq: Option<u64>,
    rows: HashMap<u64, (u64, Value)>,
    /// Held rows changed past their seq (`stale`), read again after the rows not held.
    stale: HashMap<u64, u64>,
    closed: HashMap<u64, u64>,
    asked: HashSet<u64>,
    /// Ids this read asked for: each row read at most once a read (the phone's `readThisRead`).
    read: HashSet<u64>,
    /// Past the chase rounds: a rows reply's newer order is not taken (the phone's `orderFrozen`).
    frozen: bool,
    settled: bool,
}

impl Load {
    fn prefix(&self) -> usize {
        self.order.iter().take_while(|id| self.rows.contains_key(id)).count()
    }

    /// Ids of the order still to read this read and not out (the phone's `toRead`).
    fn to_read(&self) -> usize {
        self.order
            .iter()
            .filter(|id| {
                (!self.rows.contains_key(id)
                    || (self.stale.contains_key(id) && !self.read.contains(id)))
                    && !self.asked.contains(id)
            })
            .count()
    }

    /// Every row of the order held and nothing out or left to read this read (`settled` aside).
    fn whole_held(&self) -> bool {
        self.asked.is_empty()
            && self.order.iter().all(|id| !self.stale.contains_key(id) || self.read.contains(id))
            && self.prefix() == self.order.len()
    }

    fn complete(&self) -> bool {
        self.settled
            && self.cursor.is_some()
            && self.order.iter().all(|id| !self.stale.contains_key(id) || self.read.contains(id))
            && self.prefix() == self.order.len()
    }

    fn since(&self) -> Value {
        let (epoch, seq) = self.cursor.clone().unwrap_or_default();
        json!({"cmd": "list-workspaces", "since": {"epoch": epoch, "seq": seq, "whole": false}})
    }

    fn ids(&self, ids: &[u64]) -> Value {
        let (epoch, seq) = self.cursor.clone().unwrap_or_default();
        json!({"cmd": "list-workspaces", "since": {"epoch": epoch, "seq": seq, "whole": false, "ids": ids}})
    }

    fn batch(&mut self) -> Vec<u64> {
        let mut batch = self
            .order
            .iter()
            .filter(|id| !self.rows.contains_key(id) && !self.asked.contains(id))
            .take(256)
            .copied()
            .collect::<Vec<_>>();
        if batch.is_empty() {
            batch = self
                .order
                .iter()
                .filter(|id| {
                    self.stale.contains_key(id)
                        && !self.asked.contains(id)
                        && !self.read.contains(id)
                })
                .take(256)
                .copied()
                .collect();
        }
        self.asked.extend(&batch);
        self.read.extend(&batch);
        batch
    }

    fn hold(&mut self, row: &Value, seq: u64) {
        let Some(id) = row["id"].as_u64() else { return };
        if self.rows.get(&id).is_some_and(|(held, _)| *held > seq) {
            return;
        }
        if self.closed.get(&id).is_some_and(|gone| *gone >= seq) {
            return;
        }
        self.rows.insert(id, (seq, row.clone()));
        if self.stale.get(&id).is_some_and(|mark| *mark <= seq) {
            self.stale.remove(&id);
        }
    }

    fn close(&mut self, id: u64, seq: u64) {
        if self.rows.get(&id).is_some_and(|(held, _)| *held > seq) {
            return;
        }
        self.rows.remove(&id);
        self.stale.remove(&id);
        let gone = self.closed.entry(id).or_insert(seq);
        *gone = (*gone).max(seq);
        if self.frozen {
            self.order.retain(|held| *held != id);
        }
    }

    fn ints(value: &Value) -> Vec<u64> {
        value.as_array().into_iter().flatten().filter_map(Value::as_u64).collect()
    }

    fn apply(&mut self, reply: &Value, asked: Option<&[u64]>) {
        if let Some(asked) = asked {
            for id in asked {
                self.asked.remove(id);
            }
        }
        let epoch = reply["epoch"].as_str().unwrap().to_string();
        let seq = reply["seq"].as_u64().unwrap();
        if self.epoch.as_ref() != Some(&epoch) {
            *self = Load { epoch: Some(epoch.clone()), ..Load::default() };
        }
        if self.order_seq.is_none_or(|at| {
            (seq > at && !(self.frozen && asked.is_some())) || (asked.is_none() && seq == at)
        }) {
            self.order_seq = Some(seq);
            self.order = Self::ints(&reply["sidebar_order"])
                .into_iter()
                .filter(|id| self.closed.get(id).is_none_or(|gone| *gone < seq))
                .collect();
        }
        if reply["too_old"] == json!(true) {
            self.rows.clear();
            self.stale.clear();
            self.cursor = Some((epoch, seq));
            self.settled = false;
            for row in reply["rows"].as_array().into_iter().flatten() {
                self.hold(row, seq);
            }
            return;
        }
        if asked.is_some() {
            // Past what the reply carried: not read, asked again (the phone's `rest`).
            for id in Self::ints(&reply["rest"]) {
                self.read.remove(&id);
            }
            for row in reply["rows"].as_array().into_iter().flatten() {
                self.hold(row, seq);
            }
            for id in Self::ints(&reply["closed"]) {
                self.close(id, seq);
            }
            self.settled = false;
            return;
        }
        for row in reply["changed"].as_array().into_iter().flatten() {
            self.hold(row, seq);
        }
        for id in Self::ints(&reply["removed"]) {
            self.close(id, seq);
        }
        for id in Self::ints(&reply["stale"]) {
            if self.rows.get(&id).is_some_and(|(held, _)| *held < seq) {
                let mark = self.stale.entry(id).or_insert(seq);
                *mark = (*mark).max(seq);
            }
        }
        if self.cursor.as_ref().is_none_or(|(_, at)| seq >= *at) {
            self.cursor = Some((epoch, seq));
        }
        self.settled = self.asked.is_empty()
            && self.stale.keys().all(|id| self.read.contains(id))
            && self.prefix() == self.order.len();
    }
}

/// The phone's adaptive window (`WorkspaceSync.SyncWindow`): requests out at once, from 2, one
/// more each reply while the throughput rises and twice the bandwidth-delay product asks for
/// more, never past 6 (about 384 KiB of rows), so a terminal's keystrokes and a chat's reads on
/// the same link never wait behind more than that.
struct Window {
    limit: usize,
    min_rtt: f64,
    bytes: f64,
    replies: f64,
    started: f64,
    last_rate: f64,
}

impl Window {
    const START: usize = 2;
    const CAP: usize = 6;

    fn new(started: f64) -> Self {
        Self {
            limit: Self::START,
            min_rtt: f64::MAX,
            bytes: 0.0,
            replies: 0.0,
            started,
            last_rate: 0.0,
        }
    }

    fn reply(&mut self, now: f64, sent: f64, bytes: usize) {
        self.min_rtt = self.min_rtt.min(now - sent);
        self.bytes += bytes as f64;
        self.replies += 1.0;
        let elapsed = now - self.started;
        if elapsed <= 0.0 {
            return;
        }
        let rate = self.bytes / elapsed;
        let average = self.bytes / self.replies;
        let wanted =
            ((2.0 * self.min_rtt * rate / average).ceil() as usize).clamp(Self::START, Self::CAP);
        if wanted > self.limit && rate > self.last_rate * 1.05 {
            self.limit += 1;
        } else if wanted < self.limit {
            self.limit = wanted;
        }
        self.last_rate = rate;
    }
}

enum Asked {
    Rows(Vec<u64>),
    /// A `since`; true for the read's last word (sent with nothing else to ask).
    Since(bool),
}

/// The phone's `WorkspaceSync.syncChaseRounds`: a read's last-word `since`s that may bring more to
/// read; past them it ends on what it holds, and what changed meanwhile comes with the next delta.
const CHASE_ROUNDS: usize = 2;

/// After: `syncList` from a held `seed`; a cursor the Mac no longer holds reads pages.
fn sync(link: &mut Link, churn: &mut Churn, start: f64, seed: Load) -> (Run, Load) {
    let mut load = seed;
    load.read.clear();
    load.frozen = false;
    let (at, reply) = link.send(churn, start, load.since());
    let mut now = at;
    if reply["too_old"] == json!(true) {
        let (mut run, held) = pages(link, churn, now);
        run.first_rows += now - start;
        run.whole += now - start;
        return (run, held);
    }
    load.apply(&reply, None);
    // The first rows the phone can draw as of this read: a held list's own top once its first
    // `since` is applied (it stays drawn; rows changed past the reply's bound stay held), a cold
    // read's inline rows.
    let mut first_rows = (load.prefix() > 0).then_some(now);
    let mut window = Window::new(start);
    window.reply(now, start, reply.to_string().len());
    // Out: (arrives, sent, what, reply), in the order sent (and so arriving).
    let mut out: BTreeMap<u64, (f64, f64, Asked, Value)> = BTreeMap::new();
    let mut sent = 0u64;
    let mut rows_since_since = 0;
    let mut since_out = false;
    let mut rounds = 0;
    while !load.complete() && !(rounds >= CHASE_ROUNDS && load.whole_held()) {
        while out.len() < window.limit {
            let batch = load.batch();
            if !batch.is_empty() {
                let (at, reply) = link.send(churn, now, load.ids(&batch));
                out.insert(sent, (at, now, Asked::Rows(batch), reply));
                sent += 1;
                continue;
            }
            if !since_out && load.asked.is_empty() && rounds < CHASE_ROUNDS {
                let (at, reply) = link.send(churn, now, load.since());
                out.insert(sent, (at, now, Asked::Since(true), reply));
                sent += 1;
                since_out = true;
            }
            break;
        }
        if !since_out && rows_since_since >= 6 && rounds < CHASE_ROUNDS {
            let (at, reply) = link.send(churn, now, load.since());
            out.insert(sent, (at, now, Asked::Since(false), reply));
            sent += 1;
            since_out = true;
            rows_since_since = 0;
        }
        let Some((_, (at, sent_at, asked, reply))) = out.pop_first() else { break };
        now = at;
        window.reply(now, sent_at, reply.to_string().len());
        match asked {
            Asked::Rows(ids) => {
                rows_since_since += 1;
                load.apply(&reply, Some(&ids));
            }
            Asked::Since(_) => {
                since_out = false;
                rows_since_since = 0;
                let before = load.to_read();
                load.apply(&reply, None);
                if !load.complete() && load.to_read() > before {
                    rounds += 1;
                    load.frozen = rounds >= CHASE_ROUNDS;
                }
            }
        }
        if first_rows.is_none() && load.prefix() > 0 {
            first_rows = Some(now);
        }
        assert!(link.replies < 10_000, "runaway sync");
    }
    // What the phone holds is the Mac's list as of the last reply, unless the read stopped
    // chasing (then as of its last `since`, the rest for the next delta).
    if load.complete() {
        let tree = link
            .mux
            .with_state(|state| state.workspaces.iter().map(|ws| ws.id).collect::<HashSet<_>>());
        let held = load.order.iter().copied().collect::<HashSet<_>>();
        assert_eq!(held, tree, "the held order is the Mac's workspaces");
    }
    let whole = now - start;
    (
        Run {
            first_rows: first_rows.map_or(whole, |at| at - start),
            whole,
            bytes_down: link.bytes_down,
            bytes_up: link.bytes_up,
            replies: link.replies,
            server: link.server,
        },
        load,
    )
}

fn open(root: &Path) -> Arc<Mux> {
    let registry =
        crate::workspace_registry::WorkspaceRegistry::open(root, "list-sync-bench").unwrap();
    Mux::from_workspace_registry(
        "list-sync-bench".to_string(),
        SurfaceOptions::default(),
        registry,
        crate::mux::ProviderWorkspaceState::default(),
        true,
    )
    .unwrap()
}

fn line(profile: &str, case: &str, arm: &str, run: &Run) -> String {
    format!(
        "LIST-SYNC-BENCH {profile} {case} {arm}: first rows {:.2} s, whole list {:.2} s, {} bytes down, {} bytes up, {} replies, daemon {:.2} s",
        run.first_rows, run.whole, run.bytes_down, run.bytes_up, run.replies, run.server
    )
}

#[test]
fn list_sync_bench() {
    if std::env::var("CMUX_LIST_SYNC_BENCH").ok().as_deref() != Some("1") {
        return;
    }
    let root = std::env::temp_dir().join(format!(
        "cmux-list-sync-bench-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = open(&root);
    for index in 0..WORKSPACES {
        mux.new_workspace(
            Some(format!("Workspace {index}: a task an agent works on")),
            Some((80, 24)),
        )
        .unwrap();
    }
    let panes = mux.with_state(|state| {
        state
            .workspaces
            .iter()
            .filter_map(|ws| {
                ws.screens.first().and_then(|screen| screen.root.pane_ids_vec().first().copied())
            })
            .collect::<Vec<_>>()
    });
    for index in 0..TABS - WORKSPACES {
        mux.new_tab_as(
            &crate::Actor::Daemon,
            Some(panes[index % panes.len()]),
            None,
            Some((80, 24)),
        )
        .unwrap();
    }
    let mut lines = Vec::new();
    let mut clock = 0.0;
    let mut landed = 0;
    for (rate, profile) in
        CHANGES_PER_SECOND.into_iter().flat_map(|rate| PROFILES.map(|profile| (rate, profile)))
    {
        let mut churn = Churn::new(0x5eed, rate, clock);
        let name = format!("{}@{rate}/s", profile.name);
        // Cold: nothing held. Before, the phone read pages and held no cursor; after, it reads
        // the same pages and holds them at the first page's cursor.
        let mut link = Link::new(&mux, profile, clock);
        let (before, _) = pages(&mut link, &mut churn, clock);
        clock += before.whole + 1.0;
        let mut link = Link::new(&mux, profile, clock);
        let (after, held) = pages(&mut link, &mut churn, clock);
        assert!(held.cursor.is_some(), "the first page carried no cursor");
        clock += after.whole + 1.0;
        lines.push(line(&name, "cold", "before", &before));
        lines.push(line(&name, "cold", "after", &after));
        // Warm: the list held, then away while the Mac changed.
        clock += AWAY_SECONDS;
        churn.until(&mux, clock);
        let mut link = Link::new(&mux, profile, clock);
        let (before, _) = pages(&mut link, &mut churn, clock);
        clock += before.whole + 1.0 + AWAY_SECONDS;
        churn.until(&mux, clock);
        let mut link = Link::new(&mux, profile, clock);
        let (after, _) = sync(&mut link, &mut churn, clock, held);
        clock += after.whole + 1.0;
        lines.push(line(&name, "warm", "before", &before));
        lines.push(line(&name, "warm", "after", &after));
        landed += churn.count;
        for line in &lines[lines.len() - 4..] {
            eprintln!("{line}");
        }
    }
    lines.push(format!("LIST-SYNC-BENCH changes landed: {landed}"));
    if let Ok(dir) = std::env::var("FAST_CHECKS_OUT") {
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(Path::new(&dir).join("list-sync-bench.txt"), lines.join("\n") + "\n")
            .unwrap();
    }
    mux.shutdown();
    drop(mux);
    let _ = std::fs::remove_dir_all(&root);
}

/// The bench's correctness, at a size `cargo test` runs every time: a cold read and a warm read
/// after 5 s away, on the relay profile, while the Mac changes 8 times a second, each end with the
/// Mac's workspaces (`sync` asserts it) and no restart; and the warm read costs a fraction of the
/// cold one.
#[test]
fn a_sync_read_converges_while_the_mac_changes_on_a_slow_link() {
    let root = std::env::temp_dir().join(format!(
        "cmux-list-sync-small-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = open(&root);
    for index in 0..200 {
        mux.new_workspace(
            Some(format!("Workspace {index}: a task an agent works on")),
            Some((80, 24)),
        )
        .unwrap();
    }
    let profile = PROFILES[2];
    let mut churn = Churn::new(0x5eed, 8.0, 0.0);
    let mut link = Link::new(&mux, profile, 0.0);
    let (cold, held) = pages(&mut link, &mut churn, 0.0);
    assert!(held.cursor.is_some(), "the first page carried no cursor");
    // 5 s away: about 40 changes among 200 workspaces.
    let mut clock = cold.whole + 5.0;
    churn.until(&mux, clock);
    let mut link = Link::new(&mux, profile, clock);
    let (warm, _) = sync(&mut link, &mut churn, clock, held);
    clock += warm.whole;
    assert!(churn.count > 40, "{} changes landed", churn.count);
    assert!(
        warm.bytes_down * 3 < cold.bytes_down,
        "warm {} bytes vs cold {}",
        warm.bytes_down,
        cold.bytes_down
    );
    assert!(clock > 0.0);
    mux.shutdown();
    drop(mux);
    let _ = std::fs::remove_dir_all(&root);
}
