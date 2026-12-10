//! Bench (off unless CMUX_LIST_SYNC_BENCH=1): a phone reading a busy Mac's list in 64 KiB
//! `list-workspaces` pages (`list-workspaces-page-v1`, what the phone does today), with the daemon
//! channel's lines as text (off) and with the mobile host's deflate envelope (on: each line of
//! 16 KiB or more deflated at `Compression::fast()`, cmux-mobile-host `link_deflate.rs` and
//! `services.rs` `daemon_frame`), on the real daemon with 1,500 workspaces and 3,500 terminal
//! tabs while the Mac changes 20 (then 8) times a second.
//!
//! The link is simulated, the daemon and the compression are not: each request costs its real
//! daemon time, then (on) its real deflate time on the Mac, then its bytes at the link's rate and
//! half a round trip, then (on) its real inflate time on the phone (measured here with flate2; the
//! phone's Apple `Compression` inflate is measured by CmuxMobileKit's `DaemonClientDeflateTests`).
//! Profiles: lan (1 ms, 1 Gbit/s), direct (5 ms, 200 Mbit/s), cellular (60 ms, 8 Mbit/s),
//! relay (300 ms, 1.5 Mbit/s), 256kbit (300 ms, 256 kbit/s). Cases: cold, and warm (30 s away
//! while the Mac changed: the phone's `known` tree is stale, so it reads the pages again).
//!
//! Prints LIST-SYNC-BENCH lines (first rows, whole list, bytes down, daemon s, deflate s, inflate
//! s), a LIST-DEFLATE line per profile with the ratio, and LIST-DEFLATE-CPU with ms per MB of
//! text and the cost on a reply under the threshold; writes them to
//! $FAST_CHECKS_OUT/list-deflate-bench.txt when that is set.
//!
//! The `snapshot` variants read the pages from one snapshot (`list-workspaces-snapshot-v1`) and
//! then catch up with `since` (`workspace-list-delta-v1`), the reply bytes and daemon time of
//! the catch-up included.
//!
//! CMUX_LIST_SYNC_BENCH=1 cargo test -p cmux-tui-core --release --lib -- list_deflate_bench --nocapture

use super::super::tests::captured_writer;
use super::*;
use crate::SurfaceOptions;
use crate::server::remote_relay::MuxRemoteRelayTestExt;
use crate::tree_wire::tree_json::RowShape;
use flate2::Compression;
use flate2::read::DeflateDecoder;
use flate2::write::DeflateEncoder;
use std::path::Path;
use std::time::Instant;

const WORKSPACES: usize = 1_500;
const TABS: usize = 3_500;

/// Bench knobs (environment), each defaulting to the bench as it was:
/// `CMUX_LIST_SYNC_BENCH_WORKSPACES` (1,500; tabs scale 7:3 with it),
/// `CMUX_LIST_SYNC_BENCH_PAGE_KIB` (comma list of page budgets, 64: the connection's
/// `list-workspaces-large-pages-v1` budget is 512), `CMUX_LIST_SYNC_BENCH_VARIANTS`,
/// `CMUX_LIST_SYNC_BENCH_PROFILES` and `CMUX_LIST_SYNC_BENCH_RATES` (comma lists of names and
/// changes a second, default all), `CMUX_LIST_SYNC_BENCH_STREAM=1` (also the streamed arm: the
/// Mac sends each next page of the snapshot as soon as the last one is written, with no request
/// between: the floor of any pipelining).
fn knob(name: &str) -> Option<String> {
    std::env::var(name).ok().filter(|value| !value.trim().is_empty())
}

fn workspaces() -> usize {
    knob("CMUX_LIST_SYNC_BENCH_WORKSPACES").and_then(|v| v.parse().ok()).unwrap_or(WORKSPACES)
}

fn tabs() -> usize {
    let workspaces = workspaces();
    if workspaces == WORKSPACES { TABS } else { workspaces * TABS / WORKSPACES }
}

fn listed(name: &str, value: &str) -> bool {
    knob(name).is_none_or(|list| list.split(',').any(|item| item.trim() == value))
}

/// `CMUX_LIST_SYNC_BENCH_WINDOWS`: the parallel windows to bench on snapshot variants (none
/// by default).
fn windows() -> Vec<usize> {
    knob("CMUX_LIST_SYNC_BENCH_WINDOWS")
        .map(|list| list.split(',').filter_map(|v| v.trim().parse().ok()).collect())
        .unwrap_or_default()
}

/// Page budgets in KiB: `N` for every page, `F-N` for a first page of F and later pages of N.
fn page_kibs() -> Vec<(usize, usize)> {
    knob("CMUX_LIST_SYNC_BENCH_PAGE_KIB")
        .map(|list| {
            list.split(',')
                .filter_map(|v| match v.trim().split_once('-') {
                    Some((first, rest)) => Some((first.parse().ok()?, rest.parse().ok()?)),
                    None => v.trim().parse().ok().map(|n| (n, n)),
                })
                .collect()
        })
        .unwrap_or_else(|| vec![(64, 64)])
}
const CHANGES_PER_SECOND: [f64; 2] = [20.0, 8.0];
const AWAY_SECONDS: f64 = 30.0;
/// The mobile host's threshold (`link_deflate::MIN_BYTES`).
const MIN_BYTES: usize = 16 * 1024;

#[derive(Clone, Copy)]
struct Profile {
    name: &'static str,
    rtt: f64,
    bits_per_second: f64,
}

const PROFILES: [Profile; 7] = [
    Profile { name: "lan", rtt: 0.001, bits_per_second: 1e9 },
    Profile { name: "direct", rtt: 0.005, bits_per_second: 200e6 },
    Profile { name: "cellular", rtt: 0.060, bits_per_second: 8e6 },
    Profile { name: "relay", rtt: 0.300, bits_per_second: 1.5e6 },
    Profile { name: "256kbit", rtt: 0.300, bits_per_second: 256e3 },
    // The slow end of a TURN relay seen on the real-link rig (20–75 KB/s, WholeListPages.swift).
    Profile { name: "turn20", rtt: 0.300, bits_per_second: 160e3 },
    // Aziz's link as measured (2026-12-10): about 4 s per 64 KiB page (17 workspaces a second),
    // round trips of 1.5 to 3.8 s, and about 150 KB/s of chat on the same link. A page of slim
    // rows is about 18 KB deflated: 2.5 s of round trip and 1.5 s at the 96 kbit/s left to it.
    Profile { name: "measured-bad", rtt: 2.5, bits_per_second: 96e3 },
];
/// The phone's deadline on one reply (`DaemonClient.defaultDeadline`): a page that takes longer
/// from its ask to its last byte is cut and asked again.
const REPLY_DEADLINE: f64 = 15.0;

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

/// What the mobile host sends for a daemon line `text` (no newline): the envelope when asked and
/// it is at least `MIN_BYTES`, else the line. Returns the bytes on the wire and the deflate time.
fn frame(deflate: bool, text: &str) -> (usize, f64, Option<Vec<u8>>) {
    if !deflate || text.len() + 1 < MIN_BYTES {
        return (text.len() + 1, 0.0, None);
    }
    let began = Instant::now();
    let mut encoder = DeflateEncoder::new(Vec::with_capacity(text.len() / 4), Compression::fast());
    encoder.write_all(text.as_bytes()).unwrap();
    let body = encoder.finish().unwrap();
    let took = began.elapsed().as_secs_f64();
    (9 + body.len(), took, Some(body))
}

fn inflate(body: &[u8], text_len: usize) -> f64 {
    let began = Instant::now();
    let mut out = Vec::with_capacity(text_len);
    DeflateDecoder::new(body).read_to_end(&mut out).unwrap();
    let took = began.elapsed().as_secs_f64();
    assert_eq!(out.len(), text_len);
    took
}

/// What the phone asked for: rows without their empty fields (`list-workspaces-omit-empty-v1`)
/// and the channel's envelope (`compression: deflate`).
/// With `snapshot`, the pages come from one snapshot (`list-workspaces-snapshot-v1`) and a
/// `since` catch-up follows the last page.
#[derive(Clone, Copy)]
struct Variant {
    name: &'static str,
    shape: RowShape,
    deflate: bool,
    snapshot: bool,
}

const VARIANTS: [Variant; 10] = [
    Variant { name: "today", shape: RowShape::Full, deflate: false, snapshot: false },
    Variant { name: "deflate", shape: RowShape::Full, deflate: true, snapshot: false },
    Variant { name: "omit-empty", shape: RowShape::OmitEmpty, deflate: false, snapshot: false },
    Variant {
        name: "omit-empty+deflate",
        shape: RowShape::OmitEmpty,
        deflate: true,
        snapshot: false,
    },
    Variant { name: "slim", shape: RowShape::Slim, deflate: false, snapshot: false },
    Variant { name: "slim+deflate", shape: RowShape::Slim, deflate: true, snapshot: false },
    Variant { name: "snapshot", shape: RowShape::Full, deflate: false, snapshot: true },
    Variant { name: "snapshot+deflate", shape: RowShape::Full, deflate: true, snapshot: true },
    Variant { name: "snapshot+slim", shape: RowShape::Slim, deflate: false, snapshot: true },
    Variant { name: "snapshot+slim+deflate", shape: RowShape::Slim, deflate: true, snapshot: true },
];

/// A writer for a connection that declared `shape`'s capability.
fn writer(shape: RowShape) -> MessageWriter {
    let (writer, _) = captured_writer();
    writer.set_row_shape(shape);
    writer
}

struct Link {
    profile: Profile,
    deflate: bool,
    snapshot: bool,
    /// The connection's writer: a snapshot is held on it between pages.
    writer: MessageWriter,
    /// The streamed arm: after the first page, the Mac writes each next page as soon as it wrote
    /// the last one, with no request from the phone (no upload, no round trip between pages).
    stream: bool,
    /// Pages in flight after the first (0: one at a time, as today). Page n is asked once page
    /// n - window has landed: a phone that knows each page's place in the snapshot (a page by
    /// index) asks for the next ones before the last one is back.
    window: usize,
    mux: Arc<Mux>,
    client: u64,
    server_free: f64,
    down_free: f64,
    up_free: f64,
    phone_free: f64,
    bytes_down: usize,
    text_down: usize,
    replies: usize,
    server: f64,
    deflating: f64,
    inflating: f64,
    /// The longest any one reply took from its ask to the phone, and the most wire bytes of one.
    longest: f64,
    largest: usize,
    /// The adaptive arm (`list-workspaces-page-bytes-v1`): each page after the first names its
    /// `page_bytes`, sized from the last reply's throughput for this many seconds of transfer.
    adaptive: Option<f64>,
    /// Other traffic on the list's stream, bits a second (`CMUX_LIST_SYNC_BENCH_BUSY_KBPS`).
    busy_bps: f64,
    /// When the read began, and when each reply was on the phone with its text bytes.
    began: f64,
    arrivals: Vec<(f64, usize)>,
}

impl Link {
    fn new(mux: &Arc<Mux>, profile: Profile, variant: Variant, now: f64) -> Self {
        Self {
            profile,
            deflate: variant.deflate,
            snapshot: variant.snapshot,
            stream: false,
            window: 0,
            writer: writer(variant.shape),
            mux: mux.clone(),
            client: mux.local_test_client(0),
            server_free: now,
            down_free: now,
            up_free: now,
            phone_free: now,
            bytes_down: 0,
            text_down: 0,
            replies: 0,
            server: 0.0,
            deflating: 0.0,
            inflating: 0.0,
            longest: 0.0,
            largest: 0,
            adaptive: None,
            busy_bps: knob("CMUX_LIST_SYNC_BENCH_BUSY_KBPS")
                .and_then(|v| v.parse::<f64>().ok())
                .map_or(0.0, |kbps| kbps * 1000.0),
            began: now,
            arrivals: Vec::new(),
        }
    }

    /// What the phone measures and asks with on the adaptive arm (`ListPageSizer`): the row text
    /// that came since the read began over the time since, times the seconds a page should take.
    /// The whole read's rate, not one reply's: with several pages on their way a reply's own
    /// time is mostly its wait behind the others.
    fn next_page_bytes(&self, now: f64, request: &mut Value) {
        let Some(target) = self.adaptive else { return };
        let took = now - self.began;
        // Only what the phone holds by `now` (with a window, later replies are still on their way).
        let text: usize =
            self.arrivals.iter().filter(|(at, _)| *at <= now).map(|(_, text)| *text).sum();
        if text == 0 || took <= 0.0 {
            return;
        }
        request["page_bytes"] = json!((text as f64 / took * target) as usize);
    }

    fn transmit(&self, bytes: usize) -> f64 {
        bytes as f64 * 8.0 / self.profile.bits_per_second
    }

    /// Down the link, which the list shares with `busy_bps` of other traffic on the same stream
    /// (chat, browser video, files: 0.5 to 1 MB/s on a working Mac). The other traffic takes its
    /// rate, and never more than half the link (two backlogged senders on one stream share it).
    fn transmit_down(&self, bytes: usize) -> f64 {
        let link = self.profile.bits_per_second;
        bytes as f64 * 8.0 / (link - self.busy_bps.min(link / 2.0))
    }

    fn send(&mut self, churn: &mut Churn, now: f64, request: Value) -> (f64, Value) {
        let line = request.to_string();
        let up_start = now.max(self.up_free);
        self.up_free = up_start + self.transmit(line.len() + 1);
        let arrives = self.up_free + self.profile.rtt / 2.0;
        let (at, reply) = self.serve(churn, arrives, request);
        self.longest = self.longest.max(at - now);
        (at, reply)
    }

    /// The Mac writes `request`'s reply once it is free after `arrives`.
    fn serve(&mut self, churn: &mut Churn, arrives: f64, request: Value) -> (f64, Value) {
        let start = arrives.max(self.server_free);
        churn.until(&self.mux, start);
        let command: Command = serde_json::from_value(request).unwrap();
        let began = Instant::now();
        let reply = handle_command(&self.mux, self.client, command, &self.writer).unwrap();
        let text = json!({"id": "m7", "ok": true, "data": &reply}).to_string();
        let served = began.elapsed().as_secs_f64();
        (self.carry(start, served, &text), reply)
    }

    /// A `cmux.protocol/2` read (`sidebar.get`, `sidebar_layout.get`) asked at `now`.
    fn resource(&mut self, churn: &mut Churn, now: f64, operation: &str) -> f64 {
        let envelope = json!({"protocol": "cmux.protocol/2", "type": "request", "id": operation,
                              "operation": operation,
                              "params": {"machine": "current", "session": "current"}})
        .to_string();
        let up_start = now.max(self.up_free);
        self.up_free = up_start + self.transmit(envelope.len() + 1);
        let start = (self.up_free + self.profile.rtt / 2.0).max(self.server_free);
        churn.until(&self.mux, start);
        let began = Instant::now();
        let text = crate::resource_router::handle_resource_message(&self.mux, &envelope)
            .unwrap()
            .to_string();
        let served = began.elapsed().as_secs_f64();
        self.carry(start, served, &text)
    }

    /// The reply `text`, written `served` seconds after `start`, goes down the link: when the
    /// phone has it.
    fn carry(&mut self, start: f64, served: f64, text: &str) -> f64 {
        self.server += served;
        // The mobile host deflates the line after the daemon wrote it, before it goes down.
        let (wire, deflate_s, body) = frame(self.deflate, text);
        self.deflating += deflate_s;
        self.server_free = start + served + deflate_s;
        // On a busy stream the reply waits for the chunk of other traffic being written (half of
        // one 64 KiB chunk on average, at the link's whole rate), then goes at the list's share.
        let ahead = if self.busy_bps > 0.0 {
            32.0 * 1024.0 * 8.0 / self.profile.bits_per_second
        } else {
            0.0
        };
        let down_start = self.server_free.max(self.down_free) + ahead;
        self.down_free = down_start + self.transmit_down(wire);
        self.bytes_down += wire;
        self.largest = self.largest.max(wire);
        self.text_down += text.len() + 1;
        self.replies += 1;
        let landed = self.down_free + self.profile.rtt / 2.0;
        let inflate_s = body.map_or(0.0, |body| inflate(&body, text.len()));
        self.inflating += inflate_s;
        self.phone_free = landed.max(self.phone_free) + inflate_s;
        self.arrivals.push((self.phone_free, text.len() + 1));
        self.phone_free
    }
}

struct Run {
    first_rows: f64,
    whole: f64,
    bytes_down: usize,
    text_down: usize,
    replies: usize,
    server: f64,
    deflating: f64,
    inflating: f64,
    longest: f64,
    largest: usize,
    /// The order and pin reads after the list (`list-personal`, `sidebar_layout.get`,
    /// `sidebar.get`): one after another as the phone sent them, and all three sent together.
    others_series: f64,
    others_together: f64,
}

/// The whole-list read (`list_pages`), then the phone's three order and pin reads timed both ways
/// on the idle link (their bytes and daemon time are not in the list's numbers).
fn pages(link: &mut Link, churn: &mut Churn, start: f64) -> Run {
    let mut run = list_pages(link, churn, start);
    let personal = || json!({"cmd": "list-personal"});
    let begin = start + run.whole + 1.0;
    let mut now = link.send(churn, begin, personal()).0;
    now = link.resource(churn, now, "sidebar_layout.get");
    now = link.resource(churn, now, "sidebar.get");
    run.others_series = now - begin;
    let begin = now + 1.0;
    let done = [
        link.send(churn, begin, personal()).0,
        link.resource(churn, begin, "sidebar_layout.get"),
        link.resource(churn, begin, "sidebar.get"),
    ];
    run.others_together = done.into_iter().fold(begin, f64::max) - begin;
    run
}

/// The phone's paged read: the first page, then each page from its `next`, one at a time.
fn list_pages(link: &mut Link, churn: &mut Churn, start: f64) -> Run {
    if link.snapshot {
        return snapshot_pages(link, churn, start);
    }
    let mut now = start;
    let mut first_rows = None;
    let mut after = None::<u64>;
    let mut rows = 0;
    loop {
        let mut request = json!({"cmd": "list-workspaces", "known": {}, "limit": 100_000});
        if let Some(after) = after {
            request = json!({"cmd": "list-workspaces", "limit": 100_000, "after": after});
            link.next_page_bytes(now, &mut request);
        }
        let (at, reply) = link.send(churn, now, request);
        now = at;
        rows += reply["workspaces"].as_array().map_or(0, Vec::len);
        first_rows.get_or_insert(now);
        match reply.get("next").and_then(Value::as_u64) {
            Some(next) => after = Some(next),
            None => break,
        }
    }
    assert!(rows >= workspaces() / 2);
    Run {
        first_rows: first_rows.unwrap() - start,
        whole: now - start,
        bytes_down: link.bytes_down,
        text_down: link.text_down,
        replies: link.replies,
        server: link.server,
        deflating: link.deflating,
        inflating: link.inflating,
        longest: link.longest,
        largest: link.largest,
        others_series: 0.0,
        others_together: 0.0,
    }
}

/// The phone's read from one snapshot: the first page with `snapshot: true`, each later page
/// naming it (a `snapshot_expired` page starts again), then the `since` catch-up from the
/// first page's cursor for what changed while the pages were read.
fn snapshot_pages(link: &mut Link, churn: &mut Churn, start: f64) -> Run {
    let mut now = start;
    let mut first_rows = None;
    let mut rows = 0;
    let mut cursor = None;
    let mut snapshot = None::<Value>;
    let mut after = None::<u64>;
    // When each page landed on the phone, for the window's sends.
    let mut landed: Vec<f64> = Vec::new();
    loop {
        let request = match (&snapshot, after) {
            (Some(id), Some(after)) => {
                let mut request = json!({"cmd": "list-workspaces", "limit": 100_000,
                                         "after": after, "snapshot": id});
                let n = landed.len();
                let asked = match link.window {
                    0 => now,
                    window if n >= window => landed[n - window],
                    _ => landed[0],
                };
                link.next_page_bytes(asked, &mut request);
                request
            }
            _ => json!({"cmd": "list-workspaces", "known": {}, "limit": 100_000,
                        "snapshot": true}),
        };
        // Streamed: every page after the first is written by the Mac on its own, as soon as it is
        // free (the request below stands for the Mac's own cut of the next page).
        let (at, reply) = if link.stream && snapshot.is_some() {
            let free = link.server_free;
            link.serve(churn, free, request)
        } else if link.window > 0 && snapshot.is_some() {
            // Asked once the page `window` before it landed (the first page went alone: its
            // reply names the snapshot).
            let n = landed.len();
            let asked = if n >= link.window { landed[n - link.window] } else { landed[0] };
            link.send(churn, asked, request)
        } else {
            link.send(churn, now, request)
        };
        landed.push(at);
        now = now.max(at);
        if reply.get("snapshot_expired").is_some() {
            (snapshot, after, rows) = (None, None, 0);
            continue;
        }
        if snapshot.is_none() {
            snapshot = reply.get("snapshot").cloned();
            cursor = Some((reply["epoch"].clone(), reply["seq"].clone()));
        }
        rows += reply["workspaces"].as_array().map_or(0, Vec::len);
        first_rows.get_or_insert(now);
        match reply.get("next").and_then(Value::as_u64) {
            Some(next) => after = Some(next),
            None => break,
        }
    }
    assert!(rows >= workspaces() / 2);
    if let Some((epoch, seq)) = cursor {
        let (at, reply) = link.send(
            churn,
            now,
            json!({"cmd": "list-workspaces", "limit": 100_000,
                   "since": {"epoch": epoch, "seq": seq}}),
        );
        now = at;
        assert!(reply.get("delta").is_some() || reply.get("since_stale").is_some(), "{reply}");
    }
    Run {
        first_rows: first_rows.unwrap() - start,
        whole: now - start,
        bytes_down: link.bytes_down,
        text_down: link.text_down,
        replies: link.replies,
        server: link.server,
        deflating: link.deflating,
        inflating: link.inflating,
        longest: link.longest,
        largest: link.largest,
        others_series: 0.0,
        others_together: 0.0,
    }
}

fn open(root: &Path) -> Arc<Mux> {
    let registry =
        crate::workspace_registry::WorkspaceRegistry::open(root, "list-deflate-bench").unwrap();
    Mux::from_workspace_registry(
        "list-deflate-bench".to_string(),
        SurfaceOptions::default(),
        registry,
        crate::mux::ProviderWorkspaceState::default(),
        true,
    )
    .unwrap()
}

fn line(name: &str, case: &str, arm: &str, run: &Run) -> String {
    format!(
        "LIST-SYNC-BENCH {name} {case} {arm}: first rows {:.3} s, whole list {:.3} s, {} bytes down ({} text), {} replies, daemon {:.3} s, deflate {:.3} s, inflate {:.3} s, longest reply {:.3} s{}, largest reply {} bytes, other reads in series {:.3} s, together {:.3} s",
        run.first_rows,
        run.whole,
        run.bytes_down,
        run.text_down,
        run.replies,
        run.server,
        run.deflating,
        run.inflating,
        run.longest,
        if run.longest > REPLY_DEADLINE { " (past the phone's deadline)" } else { "" },
        run.largest,
        run.others_series,
        run.others_together
    )
}

/// The CPU of the envelope on one machine, on real page lines: ms per MB of text to deflate (the
/// Mac's mobile host) and to inflate (the phone, as flate2 here), and what a line under the
/// threshold costs (the length check alone: it is sent as it is).
fn cpu(mux: &Arc<Mux>, row_shape: RowShape) -> Vec<String> {
    let client = mux.local_test_client(0);
    let shape = match row_shape {
        RowShape::Full => "full",
        RowShape::OmitEmpty => "omit-empty",
        RowShape::Slim => "slim",
    };
    let mut texts = Vec::new();
    let mut after = None::<u64>;
    loop {
        let request = match after {
            None => json!({"cmd": "list-workspaces", "known": {}, "limit": 100_000}),
            Some(after) => json!({"cmd": "list-workspaces", "limit": 100_000, "after": after}),
        };
        let writer = writer(row_shape);
        let reply =
            handle_command(mux, client, serde_json::from_value(request).unwrap(), &writer).unwrap();
        texts.push(json!({"id": "m7", "ok": true, "data": &reply}).to_string());
        match reply.get("next").and_then(Value::as_u64) {
            Some(next) => after = Some(next),
            None => break,
        }
    }
    let whole = {
        let writer = writer(row_shape);
        let reply = handle_command(
            mux,
            client,
            serde_json::from_value(json!({"cmd": "list-workspaces"})).unwrap(),
            &writer,
        )
        .unwrap();
        json!({"id": "m7", "ok": true, "data": &reply}).to_string()
    };
    let mut out = Vec::new();
    let rows: Vec<usize> = texts
        .iter()
        .flat_map(|text| {
            let reply: Value = serde_json::from_str(text).unwrap();
            reply["data"]["workspaces"]
                .as_array()
                .unwrap()
                .iter()
                .map(|row| row.to_string().len())
                .collect::<Vec<_>>()
        })
        .collect();
    out.push(format!(
        "LIST-ROW-BYTES {shape}: {} rows, {:.0} bytes a row on average, {} pages",
        rows.len(),
        rows.iter().sum::<usize>() as f64 / rows.len().max(1) as f64,
        texts.len()
    ));
    for (name, set) in [("pages", texts.clone()), ("whole-tree", vec![whole])] {
        let text_bytes: usize = set.iter().map(String::len).sum();
        let mut wire = 0;
        let mut deflate_s = f64::MAX;
        let mut inflate_s = f64::MAX;
        for _ in 0..5 {
            let mut d = 0.0;
            let mut i = 0.0;
            wire = 0;
            for text in &set {
                let (bytes, took, body) = frame(true, text);
                wire += bytes;
                d += took;
                if let Some(body) = body {
                    i += inflate(&body, text.len());
                }
            }
            deflate_s = deflate_s.min(d);
            inflate_s = inflate_s.min(i);
        }
        let mb = text_bytes as f64 / 1e6;
        out.push(format!(
            "LIST-DEFLATE-CPU {shape} {name}: {} lines, {text_bytes} bytes text, {wire} bytes wire, ratio {:.2}x, deflate {:.2} ms/MB, inflate {:.2} ms/MB",
            set.len(),
            text_bytes as f64 / wire as f64,
            deflate_s * 1e3 / mb,
            inflate_s * 1e3 / mb
        ));
    }
    // Levels on the pages: what a slower level would buy.
    for level in [1, 3, 6, 9] {
        let began = Instant::now();
        let mut wire = 0;
        for text in &texts {
            let mut encoder = DeflateEncoder::new(Vec::new(), Compression::new(level));
            encoder.write_all(text.as_bytes()).unwrap();
            wire += 9 + encoder.finish().unwrap().len();
        }
        let text_bytes: usize = texts.iter().map(String::len).sum();
        out.push(format!(
            "LIST-DEFLATE-LEVEL {shape} {level}: ratio {:.2}x, deflate {:.2} ms/MB",
            text_bytes as f64 / wire as f64,
            began.elapsed().as_secs_f64() * 1e3 / (text_bytes as f64 / 1e6)
        ));
    }
    if row_shape != RowShape::Full {
        return out;
    }
    // A small reply (an identify, an `unchanged`): sent as it is, behind one length check.
    let small = r#"{"id":"m3","ok":true,"data":{"unchanged":true}}"#.to_string();
    let began = Instant::now();
    let mut sent = 0;
    for _ in 0..1_000_000 {
        sent += std::hint::black_box(frame(true, std::hint::black_box(&small))).0;
    }
    out.push(format!(
        "LIST-DEFLATE-SMALL: a {}-byte reply goes as {} bytes, {:.1} ns per reply",
        small.len() + 1,
        sent / 1_000_000,
        began.elapsed().as_secs_f64() * 1e9 / 1e6
    ));
    out
}

#[test]
fn list_deflate_bench() {
    if std::env::var("CMUX_LIST_SYNC_BENCH").ok().as_deref() != Some("1") {
        return;
    }
    let root = std::env::temp_dir().join(format!(
        "cmux-list-deflate-bench-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = open(&root);
    for index in 0..workspaces() {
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
    for index in 0..tabs() - workspaces() {
        mux.new_tab_as(
            &crate::Actor::Daemon,
            Some(panes[index % panes.len()]),
            None,
            Some((80, 24)),
        )
        .unwrap();
    }
    let mut lines = cpu(&mux, RowShape::Full);
    lines.extend(cpu(&mux, RowShape::OmitEmpty));
    lines.extend(cpu(&mux, RowShape::Slim));
    for line in &lines {
        eprintln!("{line}");
    }
    let mut clock = 0.0;
    let runs = knob("CMUX_LIST_SYNC_BENCH_RUNS").and_then(|v| v.parse().ok()).unwrap_or(1usize);
    let stream = knob("CMUX_LIST_SYNC_BENCH_STREAM").as_deref() == Some("1");
    // `CMUX_LIST_SYNC_BENCH_ADAPTIVE=2` (seconds a page should take): the adaptive arm, run with
    // the 64 KiB page spec (its first page), every later page sized by the phone.
    let adaptive = knob("CMUX_LIST_SYNC_BENCH_ADAPTIVE").and_then(|v| v.parse::<f64>().ok());
    for (rate, profile) in CHANGES_PER_SECOND
        .into_iter()
        .filter(|rate| listed("CMUX_LIST_SYNC_BENCH_RATES", &rate.to_string()))
        .flat_map(|rate| PROFILES.map(|profile| (rate, profile)))
        .filter(|(_, profile)| listed("CMUX_LIST_SYNC_BENCH_PROFILES", profile.name))
    {
        let mut churn = Churn::new(0x5eed, rate, clock);
        let name = format!("{}@{rate}/s", profile.name);
        let at = lines.len();
        for case in ["cold", "warm"] {
            if case == "warm" {
                clock += AWAY_SECONDS;
                churn.until(&mux, clock);
            }
            for variant in
                VARIANTS.into_iter().filter(|v| listed("CMUX_LIST_SYNC_BENCH_VARIANTS", v.name))
            {
                for (first_kib, kib) in page_kibs() {
                    // Paging modes: serial (0), a window of K pages in flight, streamed.
                    let mut modes = vec![(0usize, false, None)];
                    let adaptive = adaptive.filter(|_| (first_kib, kib) == (64, 64));
                    if let Some(target) = adaptive {
                        modes.push((0, false, Some(target)));
                    }
                    if variant.snapshot {
                        for k in windows() {
                            modes.push((k, false, None));
                            if let Some(target) = adaptive {
                                modes.push((k, false, Some(target)));
                            }
                        }
                        if stream {
                            modes.push((0, true, None));
                        }
                    }
                    for (window, streamed, target) in modes {
                        for run_index in 0..runs {
                            let mut link = Link::new(&mux, profile, variant, clock);
                            link.writer.set_list_page_bytes(first_kib * 1024, kib * 1024);
                            link.stream = streamed;
                            link.window = window;
                            link.adaptive = target;
                            let run = pages(&mut link, &mut churn, clock);
                            clock += run.whole + run.others_series + run.others_together + 4.0;
                            let mode = if let Some(target) = target {
                                let paging =
                                    if window > 0 { format!("k{window}") } else { "serial".into() };
                                format!("{paging}+adaptive{target}s")
                            } else if streamed {
                                "stream".to_string()
                            } else if window > 0 {
                                format!("k{window}")
                            } else {
                                "serial".to_string()
                            };
                            let size = if first_kib == kib {
                                format!("{kib}KiB")
                            } else {
                                format!("{first_kib}-{kib}KiB")
                            };
                            let busy = if link.busy_bps > 0.0 { "+busy" } else { "" };
                            let arm = format!("{}+{mode}{busy}@{size}#{run_index}", variant.name);
                            lines.push(line(&name, case, &arm, &run));
                        }
                    }
                }
            }
        }
        for line in &lines[at..] {
            eprintln!("{line}");
        }
    }
    if let Ok(dir) = std::env::var("FAST_CHECKS_OUT") {
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(Path::new(&dir).join("list-deflate-bench.txt"), lines.join("\n") + "\n")
            .unwrap();
    }
    mux.shutdown();
    drop(mux);
    let _ = std::fs::remove_dir_all(&root);
}

/// The envelope's arithmetic at a size `cargo test` runs every time: page lines of 200 real rows
/// go at least 4x smaller, and inflate back to their text.
#[test]
fn a_page_of_real_rows_deflates_at_least_four_times() {
    let root = std::env::temp_dir().join(format!("cmux-list-deflate-small-{}", std::process::id()));
    let mux = open(&root);
    for index in 0..200 {
        mux.new_workspace(Some(format!("Workspace {index}")), Some((80, 24))).unwrap();
    }
    let client = mux.local_test_client(0);
    let writer = writer(RowShape::Full);
    let reply = handle_command(
        &mux,
        client,
        serde_json::from_value(json!({"cmd": "list-workspaces", "known": {}, "limit": 100_000}))
            .unwrap(),
        &writer,
    )
    .unwrap();
    let text = json!({"id": "m7", "ok": true, "data": &reply}).to_string();
    assert!(text.len() >= MIN_BYTES, "a page of 200 rows is {} bytes", text.len());
    let (wire, _, body) = frame(true, &text);
    inflate(&body.unwrap(), text.len());
    assert!(wire * 4 < text.len(), "{wire} of {}", text.len());
    mux.shutdown();
    drop(mux);
    let _ = std::fs::remove_dir_all(&root);
}

/// `list-workspaces-large-pages-v1`: the first page stays within the default 64 KiB (the phone's
/// first rows come as soon as before), later pages go up to 1 MiB, and a connection that did not
/// declare it keeps 64 KiB pages.
#[test]
fn large_pages_keep_the_first_page_small_and_grow_the_rest() {
    let root = std::env::temp_dir().join(format!("cmux-list-large-pages-{}", std::process::id()));
    let mux = open(&root);
    for index in 0..600 {
        mux.new_workspace(Some(format!("Workspace {index}: a task")), Some((80, 24))).unwrap();
    }
    let client = mux.local_test_client(0);
    let read = |writer: &MessageWriter| {
        let mut sizes = Vec::new();
        let mut after: Option<u64> = None;
        loop {
            let mut ask = json!({"cmd": "list-workspaces", "known": {}, "limit": 100_000});
            if let Some(after) = after {
                ask["after"] = json!(after);
            }
            let reply =
                handle_command(&mux, client, serde_json::from_value(ask).unwrap(), writer).unwrap();
            let rows = reply["workspaces"].as_array().unwrap();
            sizes.push((rows.len(), serde_json::to_string(rows).unwrap().len()));
            match reply.get("next").and_then(Value::as_u64) {
                Some(next) => after = Some(next),
                None => return sizes,
            }
        }
    };
    let small = writer(RowShape::Full);
    let default = read(&small);
    assert!(default.len() > 2, "600 full rows span pages of 64 KiB: {default:?}");
    assert!(default.iter().all(|(_, bytes)| *bytes <= LIST_WORKSPACES_PAGE_BYTES + 4096));
    let large = writer(RowShape::Full);
    large.set_large_list_pages(true);
    let pages = read(&large);
    assert_eq!(pages[0].0, default[0].0, "the first page is the default's: {pages:?}");
    assert_eq!(pages.len(), 2, "the rest fits one 1 MiB page: {pages:?}");
    assert_eq!(pages.iter().map(|(rows, _)| rows).sum::<usize>(), 600);
    assert!(pages[1].1 <= LIST_WORKSPACES_LARGE_PAGE_BYTES + 4096);
    mux.shutdown();
    drop(mux);
    let _ = std::fs::remove_dir_all(&root);
}

/// `list-workspaces-page-bytes-v1`: a page's `page_bytes` sizes it, clamped to 64 KiB..1 MiB, and a
/// page without it keeps the connection's budget.
#[test]
fn page_bytes_sizes_a_page_within_its_bounds() {
    let root = std::env::temp_dir().join(format!("cmux-list-page-bytes-{}", std::process::id()));
    let mux = open(&root);
    for index in 0..600 {
        mux.new_workspace(Some(format!("Workspace {index}: a task")), Some((80, 24))).unwrap();
    }
    let client = mux.local_test_client(0);
    let writer = writer(RowShape::Full);
    let page = |page_bytes: Option<usize>| {
        let mut ask = json!({"cmd": "list-workspaces", "known": {}, "limit": 100_000});
        if let Some(page_bytes) = page_bytes {
            ask["page_bytes"] = json!(page_bytes);
        }
        let reply =
            handle_command(&mux, client, serde_json::from_value(ask).unwrap(), &writer).unwrap();
        let rows = reply["workspaces"].as_array().unwrap();
        (rows.len(), serde_json::to_string(rows).unwrap().len())
    };
    let (default_rows, default_bytes) = page(None);
    assert!(default_bytes <= LIST_WORKSPACES_PAGE_BYTES + 4096);
    assert_eq!(page(Some(1)).0, default_rows, "below 64 KiB reads as 64 KiB");
    let (rows, bytes) = page(Some(200 * 1024));
    assert!(rows > default_rows * 2 && bytes <= 200 * 1024 + 4096, "{rows} rows, {bytes} bytes");
    let (rows, bytes) = page(Some(64 * 1024 * 1024));
    assert!(bytes <= LIST_WORKSPACES_LARGE_PAGE_BYTES + 4096, "{rows} rows, {bytes} bytes");
    mux.shutdown();
    drop(mux);
    let _ = std::fs::remove_dir_all(&root);
}
