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

fn page_kibs() -> Vec<usize> {
    knob("CMUX_LIST_SYNC_BENCH_PAGE_KIB")
        .map(|list| list.split(',').filter_map(|v| v.trim().parse().ok()).collect())
        .unwrap_or_else(|| vec![64])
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

const PROFILES: [Profile; 5] = [
    Profile { name: "lan", rtt: 0.001, bits_per_second: 1e9 },
    Profile { name: "direct", rtt: 0.005, bits_per_second: 200e6 },
    Profile { name: "cellular", rtt: 0.060, bits_per_second: 8e6 },
    Profile { name: "relay", rtt: 0.300, bits_per_second: 1.5e6 },
    Profile { name: "256kbit", rtt: 0.300, bits_per_second: 256e3 },
];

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
}

impl Link {
    fn new(mux: &Arc<Mux>, profile: Profile, variant: Variant, now: f64) -> Self {
        Self {
            profile,
            deflate: variant.deflate,
            snapshot: variant.snapshot,
            stream: false,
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
        }
    }

    fn transmit(&self, bytes: usize) -> f64 {
        bytes as f64 * 8.0 / self.profile.bits_per_second
    }

    fn send(&mut self, churn: &mut Churn, now: f64, request: Value) -> (f64, Value) {
        let line = request.to_string();
        let up_start = now.max(self.up_free);
        self.up_free = up_start + self.transmit(line.len() + 1);
        let arrives = self.up_free + self.profile.rtt / 2.0;
        self.serve(churn, arrives, request)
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
        self.server += served;
        // The mobile host deflates the line after the daemon wrote it, before it goes down.
        let (wire, deflate_s, body) = frame(self.deflate, &text);
        self.deflating += deflate_s;
        self.server_free = start + served + deflate_s;
        let down_start = self.server_free.max(self.down_free);
        self.down_free = down_start + self.transmit(wire);
        self.bytes_down += wire;
        self.text_down += text.len() + 1;
        self.replies += 1;
        let landed = self.down_free + self.profile.rtt / 2.0;
        let inflate_s = body.map_or(0.0, |body| inflate(&body, text.len()));
        self.inflating += inflate_s;
        self.phone_free = landed.max(self.phone_free) + inflate_s;
        (self.phone_free, reply)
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
}

/// The phone's paged read: the first page, then each page from its `next`, one at a time.
fn pages(link: &mut Link, churn: &mut Churn, start: f64) -> Run {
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
    loop {
        let request = match (&snapshot, after) {
            (Some(id), Some(after)) => json!({"cmd": "list-workspaces", "limit": 100_000,
                                              "after": after, "snapshot": id}),
            _ => json!({"cmd": "list-workspaces", "known": {}, "limit": 100_000,
                        "snapshot": true}),
        };
        // Streamed: every page after the first is written by the Mac on its own, as soon as it is
        // free (the request below stands for the Mac's own cut of the next page).
        let (at, reply) = if link.stream && snapshot.is_some() {
            let free = link.server_free;
            link.serve(churn, free, request)
        } else {
            link.send(churn, now, request)
        };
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
        "LIST-SYNC-BENCH {name} {case} {arm}: first rows {:.3} s, whole list {:.3} s, {} bytes down ({} text), {} replies, daemon {:.3} s, deflate {:.3} s, inflate {:.3} s",
        run.first_rows,
        run.whole,
        run.bytes_down,
        run.text_down,
        run.replies,
        run.server,
        run.deflating,
        run.inflating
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
                for kib in page_kibs() {
                    for streamed in [false, true] {
                        if streamed && !(stream && variant.snapshot) {
                            continue;
                        }
                        for run_index in 0..runs {
                            let mut link = Link::new(&mux, profile, variant, clock);
                            link.writer.set_list_page_bytes(kib * 1024);
                            link.stream = streamed;
                            let run = pages(&mut link, &mut churn, clock);
                            clock += run.whole + 1.0;
                            let arm = format!(
                                "{}{}@{kib}KiB#{run_index}",
                                variant.name,
                                if streamed { "+stream" } else { "" }
                            );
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
