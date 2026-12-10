//! Bench (off unless CMUX_LIST_DISPLAY_BENCH=1): a phone reading a busy Mac's list, before
//! (`list-workspaces-page-v1`: 64 KiB pages one after another, the phone's read today) and after
//! (`list-display-open`: S's ids and first page in the reply, every other page pushed without
//! being asked, each change as an anchor delta ahead of the next page), on the real daemon with
//! 1,500 workspaces and 3,500 terminal tabs while the Mac changes 20 (then 8) times a second
//! (renames; one in twenty a new workspace, one in twenty a close). Same link model, workload and
//! profiles as LIST-SYNC-BENCH (#77177), so the numbers compare.
//!
//! The link is simulated, the daemon is not: each request and each pushed page or delta costs its
//! real time in the daemon, plus half a round trip and its bytes at the link's rate. The daemon
//! writes its next push when the link takes it (a socket's backpressure), so a change landing
//! meanwhile goes out before the next page. Profiles: direct (5 ms, 200 Mbit/s), cellular (60 ms,
//! 8 Mbit/s), relay (300 ms, 1.5 Mbit/s). Cases: cold (nothing held), and warm (after: the list
//! held at `{snapshot, seq}`, then 30 s away while the Mac changed, then a resume). Prints
//! LIST-DISPLAY-BENCH lines and checks the phone's list against the Mac's at the end.
//!
//! CMUX_LIST_DISPLAY_BENCH=1 cargo test -p cmux-tui-core --release --lib -- list_display_bench --nocapture

use super::super::tests::captured_writer;
use super::*;
use crate::SurfaceOptions;
use crate::server::remote_relay::MuxRemoteRelayTestExt;
use cmux_mobile_workspaces_list::paged::PagedList;

const WORKSPACES: usize = 1_500;
const TABS: usize = 3_500;
const CHANGES_PER_SECOND: [f64; 2] = [20.0, 8.0];
const AWAY_SECONDS: f64 = 30.0;
/// The daemon's coalescing of changes into one delta, on the simulated clock.
const COALESCE_SECONDS: f64 = 0.05;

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

/// The Mac's changes on the simulated clock (as LIST-SYNC-BENCH's).
struct Churn {
    per_second: f64,
    next_at: f64,
    count: u64,
    rng: u64,
    /// When the last change landed.
    last_at: f64,
}

impl Churn {
    fn new(seed: u64, per_second: f64, now: f64) -> Self {
        Self { per_second, next_at: now, count: 0, rng: seed | 1, last_at: f64::NEG_INFINITY }
    }

    fn random(&mut self) -> u64 {
        self.rng ^= self.rng << 13;
        self.rng ^= self.rng >> 7;
        self.rng ^= self.rng << 17;
        self.rng
    }

    /// Lands every change due by `now`; true when one landed.
    fn until(&mut self, mux: &Arc<Mux>, now: f64) -> bool {
        let mut landed = false;
        while self.next_at <= now {
            self.last_at = self.next_at;
            self.next_at += 1.0 / self.per_second;
            self.count += 1;
            landed = true;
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
        landed
    }
}

/// One phone line on the simulated link.
struct Link {
    profile: Profile,
    server_free: f64,
    down_free: f64,
    up_free: f64,
    bytes_down: usize,
    bytes_up: usize,
    lines_down: usize,
    server: f64,
}

impl Link {
    fn new(profile: Profile, now: f64) -> Self {
        Self {
            profile,
            server_free: now,
            down_free: now,
            up_free: now,
            bytes_down: 0,
            bytes_up: 0,
            lines_down: 0,
            server: 0.0,
        }
    }

    fn transmit(&self, bytes: usize) -> f64 {
        bytes as f64 * 8.0 / self.profile.bits_per_second
    }

    /// A request line up: when it reaches the daemon.
    fn up(&mut self, now: f64, bytes: usize) -> f64 {
        self.bytes_up += bytes + 1;
        let start = now.max(self.up_free);
        self.up_free = start + self.transmit(bytes + 1);
        self.up_free + self.profile.rtt / 2.0
    }

    /// The daemon's work, started at `at`, of `seconds` real time.
    fn work(&mut self, at: f64, seconds: f64) -> f64 {
        self.server += seconds;
        self.server_free = at.max(self.server_free) + seconds;
        self.server_free
    }

    /// A line down, written at `at`: when its last byte reaches the phone.
    fn down(&mut self, at: f64, bytes: usize) -> f64 {
        let start = at.max(self.down_free);
        self.down_free = start + self.transmit(bytes + 1);
        self.bytes_down += bytes + 1;
        self.lines_down += 1;
        self.down_free + self.profile.rtt / 2.0
    }
}

struct Run {
    first_rows: f64,
    whole: f64,
    bytes_down: usize,
    bytes_up: usize,
    lines: usize,
    server: f64,
}

impl Run {
    fn of(link: &Link, start: f64, first_rows: f64, whole: f64) -> Self {
        Self {
            first_rows: first_rows - start,
            whole: whole - start,
            bytes_down: link.bytes_down,
            bytes_up: link.bytes_up,
            lines: link.lines_down,
            server: link.server,
        }
    }
}

fn handle(mux: &Arc<Mux>, client: u64, request: Value) -> (f64, String) {
    let command: Command = serde_json::from_value(request).unwrap();
    let (writer, _) = captured_writer();
    let began = Instant::now();
    let reply = handle_command(mux, client, command, &writer).unwrap().to_string();
    (began.elapsed().as_secs_f64(), reply)
}

/// Before: `known` with a limit, then each page from its `next`, one request at a time.
fn before(mux: &Arc<Mux>, profile: Profile, churn: &mut Churn, start: f64) -> Run {
    let client = mux.local_test_client(0);
    let mut link = Link::new(profile, start);
    let mut now = start;
    let mut first_rows = None;
    let mut after = None::<u64>;
    loop {
        let request = match after {
            None => json!({"cmd": "list-workspaces", "known": {}, "limit": 100_000}),
            Some(after) => json!({"cmd": "list-workspaces", "limit": 100_000, "after": after}),
        };
        let at = link.up(now, request.to_string().len());
        churn.until(mux, at.max(link.server_free));
        let (seconds, reply) = handle(mux, client, request);
        let done = link.work(at, seconds);
        now = link.down(done, reply.len());
        first_rows.get_or_insert(now);
        let reply: Value = serde_json::from_str(&reply).unwrap();
        match reply.get("next").and_then(Value::as_u64) {
            Some(next) => after = Some(next),
            None => break,
        }
    }
    Run::of(&link, start, first_rows.unwrap_or(now), now)
}

fn request(resume: Option<Resume>) -> OpenRequest {
    OpenRequest {
        presentation: Presentation::NeedsYou,
        mac: Some("mac-a".into()),
        folds: Folds::default(),
        other_sections_shown: false,
        resume,
        first_bytes: None,
    }
}

fn timed<T>(work: impl FnOnce() -> T) -> (f64, T) {
    let began = Instant::now();
    let out = work();
    (began.elapsed().as_secs_f64(), out)
}

/// After, cold: open, then the pushed pages and deltas until the phone holds the whole list.
/// Returns the run and the phone's list, held at its `{snapshot, seq}`.
fn after_cold(mux: &Arc<Mux>, profile: Profile, churn: &mut Churn, start: f64) -> (Run, PagedList) {
    let client = mux.local_test_client(0);
    let mut link = Link::new(profile, start);
    let open = json!({"cmd": "list-display-open", "presentation": "needs_you", "mac": "mac-a"});
    let at = link.up(start, open.to_string().len());
    churn.until(mux, at);
    let (seconds, (channel, opening)) =
        timed(|| Channel::open(mux, client, request(None)).unwrap());
    let Opening::Fresh { opened, .. } = opening else { panic!("not a fresh open") };
    let reply = serde_json::to_string(&opened).unwrap();
    let done = link.work(at, seconds);
    let first_rows = link.down(done, reply.len());
    let mut phone = PagedList::open(opened);
    let mut changed_since_delta = false;
    let mut whole = first_rows;
    loop {
        // The daemon writes its next push when the link takes it.
        let t = link.server_free.max(link.down_free);
        changed_since_delta |= churn.until(mux, t);
        let mut channel = channel.lock().unwrap();
        if changed_since_delta && t >= churn.last_at + COALESCE_SECONDS {
            changed_since_delta = false;
            let (seconds, delta) = timed(|| channel.advance(mux).unwrap());
            let done = link.work(t, seconds);
            if let Some(delta) = delta {
                let line = serde_json::to_string(&delta).unwrap();
                let arrives = link.down(done, line.len());
                phone.add_delta(delta).unwrap();
                if !phone.is_whole() {
                    whole = arrives;
                }
            }
            continue;
        }
        let (seconds, page) =
            timed(|| channel.next_page().map(|page| (serde_json::to_string(&page).unwrap(), page)));
        let Some((line, page)) = page else { break };
        let done = link.work(t, seconds);
        whole = link.down(done, line.len());
        phone.add_page(page).unwrap();
    }
    assert!(phone.is_whole(), "the phone holds the whole list");
    channel.lock().unwrap().close();
    (Run::of(&link, start, first_rows, whole), phone)
}

/// After, warm: the held list resumes at its `{snapshot, seq}`: one reply with what changed.
fn after_warm(
    mux: &Arc<Mux>,
    profile: Profile,
    churn: &mut Churn,
    start: f64,
    phone: &mut PagedList,
) -> Run {
    let client = mux.local_test_client(0);
    let mut link = Link::new(profile, start);
    let resume = Resume { snapshot: phone.snapshot().to_owned(), seq: phone.seq() };
    let line = json!({"cmd": "list-display-open", "presentation": "needs_you", "mac": "mac-a",
                      "resume": {"snapshot": resume.snapshot, "seq": resume.seq}});
    let at = link.up(start, line.to_string().len());
    churn.until(mux, at);
    let (seconds, (channel, opening)) =
        timed(|| Channel::open(mux, client, request(Some(resume))).unwrap());
    let done = link.work(at, seconds);
    let Opening::Resumed { snapshot, deltas } = opening else { panic!("not resumed") };
    let reply =
        serde_json::to_string(&json!({"snapshot": snapshot, "resumed": true, "deltas": deltas}))
            .unwrap();
    let arrives = link.down(done, reply.len());
    for delta in deltas {
        phone.add_delta(delta).unwrap();
    }
    channel.lock().unwrap().close();
    Run::of(&link, start, arrives, arrives)
}

fn open_mux(root: &Path) -> Arc<Mux> {
    let registry =
        crate::workspace_registry::WorkspaceRegistry::open(root, "list-display-bench").unwrap();
    Mux::from_workspace_registry(
        "list-display-bench".to_string(),
        SurfaceOptions::default(),
        registry,
        crate::mux::ProviderWorkspaceState::default(),
        true,
    )
    .unwrap()
}

fn line(profile: &str, case: &str, arm: &str, run: &Run) -> String {
    format!(
        "LIST-DISPLAY-BENCH {profile} {case} {arm}: first rows {:.2} s, whole list {:.2} s, {} bytes down, {} bytes up, {} lines down, daemon {:.2} s",
        run.first_rows, run.whole, run.bytes_down, run.bytes_up, run.lines, run.server
    )
}

#[test]
fn list_display_bench() {
    if std::env::var("CMUX_LIST_DISPLAY_BENCH").ok().as_deref() != Some("1") {
        return;
    }
    let root = std::env::temp_dir().join(format!(
        "cmux-list-display-bench-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = open_mux(&root);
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
    let client = mux.local_test_client(0);
    let mut lines = Vec::new();
    let mut clock = 0.0;
    for (rate, profile) in
        CHANGES_PER_SECOND.into_iter().flat_map(|rate| PROFILES.map(|profile| (rate, profile)))
    {
        let mut churn = Churn::new(0x5eed, rate, clock);
        let name = format!("{}@{rate}/s", profile.name);
        let cold_before = before(&mux, profile, &mut churn, clock);
        clock += cold_before.whole + 1.0;
        let (cold_after, mut phone) = after_cold(&mux, profile, &mut churn, clock);
        clock += cold_after.whole + 1.0;
        // What the phone draws is the Mac's list, row by row.
        let (now, _) = display_now(&mux, client, &request(None)).unwrap();
        let drawn: Vec<String> = phone.visible().into_iter().map(DisplayEntry::id).collect();
        let pending = churn.until(&mux, clock);
        if !pending {
            assert_eq!(drawn, now.iter().map(DisplayEntry::id).collect::<Vec<_>>());
        }
        clock += AWAY_SECONDS;
        churn.until(&mux, clock);
        let warm_before = before(&mux, profile, &mut churn, clock);
        clock += warm_before.whole + 1.0 + AWAY_SECONDS;
        churn.until(&mux, clock);
        let warm_after = after_warm(&mux, profile, &mut churn, clock, &mut phone);
        clock += warm_after.whole + 1.0;
        let (now, _) = display_now(&mux, client, &request(None)).unwrap();
        let drawn: Vec<String> = phone.visible().into_iter().map(DisplayEntry::id).collect();
        assert_eq!(
            drawn,
            now.iter().map(DisplayEntry::id).collect::<Vec<_>>(),
            "after a resume the phone's list is the Mac's"
        );
        for (case, arm, run) in [
            ("cold", "before", &cold_before),
            ("cold", "after", &cold_after),
            ("warm", "before", &warm_before),
            ("warm", "after", &warm_after),
        ] {
            let text = line(&name, case, arm, run);
            eprintln!("{text}");
            lines.push(text);
        }
    }
    if let Ok(dir) = std::env::var("FAST_CHECKS_OUT") {
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(Path::new(&dir).join("list-display-bench.txt"), lines.join("\n") + "\n")
            .unwrap();
    }
    mux.shutdown();
    let _ = std::fs::remove_dir_all(root);
}
