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
//!
//! `list_page_bytes_bench` (the same switch) is the phone's read as it ships: slim rows, the
//! deflate envelope, one snapshot, six pages on their way at once after the first, with the pages
//! as they were (64 KiB) and sized to the link (`list-workspaces-page-bytes-v1`, the phone's
//! `ListPageSizer`), at 1,000, 1,500 and 3,500 workspaces. Prints LIST-PAGE-BYTES-BENCH lines.
//!
//! CMUX_LIST_SYNC_BENCH=1 cargo test -p cmux-tui-core --release --lib -- list_page_bytes_bench --nocapture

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

/// `CMUX_LIST_SYNC_BENCH_WORKSPACES` / `_TABS` size the Mac (default 1,500 / 3,500).
fn sized(name: &str, default: usize) -> usize {
    std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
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
    mux: Arc<Mux>,
    client: u64,
    server_free: f64,
    down_free: f64,
    up_free: f64,
    phone_free: f64,
    bytes_down: usize,
    text_down: usize,
    /// The last reply's line, in bytes of text.
    last_text: usize,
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
            writer: writer(variant.shape),
            mux: mux.clone(),
            client: mux.local_test_client(0),
            server_free: now,
            down_free: now,
            up_free: now,
            phone_free: now,
            bytes_down: 0,
            text_down: 0,
            last_text: 0,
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
        self.last_text = text.len() + 1;
        self.replies += 1;
        let landed = self.down_free + self.profile.rtt / 2.0;
        let inflate_s = body.map_or(0.0, |body| inflate(&body, text.len()));
        self.inflating += inflate_s;
        self.phone_free = landed.max(self.phone_free) + inflate_s;
        (self.phone_free, reply)
    }
}

struct Run {
    rtt: f64,
    bits_per_second: f64,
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
    assert!(rows >= sized("CMUX_LIST_SYNC_BENCH_WORKSPACES", WORKSPACES) / 2);
    Run {
        rtt: link.profile.rtt,
        bits_per_second: link.profile.bits_per_second,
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
        let (at, reply) = link.send(churn, now, request);
        now = at;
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
    assert!(rows >= sized("CMUX_LIST_SYNC_BENCH_WORKSPACES", WORKSPACES) / 2);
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
        rtt: link.profile.rtt,
        bits_per_second: link.profile.bits_per_second,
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

/// The whole list's time split: a round trip per page waiting (the serial reads), the bytes at
/// the link's rate, and the rest (daemon, deflate, inflate); `pipelined` is the same bytes read
/// with every page asked at once (one round trip, then the bytes and the CPU back to back).
fn line(name: &str, case: &str, arm: &str, run: &Run) -> String {
    let waiting = run.replies as f64 * run.rtt;
    let transfer = run.bytes_down as f64 * 8.0 / run.bits_per_second;
    let pipelined = run.rtt + transfer.max(run.server + run.deflating) + run.inflating;
    format!(
        "LIST-SYNC-BENCH {name} {case} {arm}: first rows {:.3} s, whole list {:.3} s (round trips {:.3} s, transfer {:.3} s, cpu {:.3} s; pipelined {:.3} s), {} bytes down ({} text), {} replies, daemon {:.3} s, deflate {:.3} s, inflate {:.3} s",
        run.first_rows,
        run.whole,
        waiting,
        transfer,
        (run.whole - waiting - transfer).max(0.0),
        pipelined,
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
    let workspaces = sized("CMUX_LIST_SYNC_BENCH_WORKSPACES", WORKSPACES);
    let tabs = sized("CMUX_LIST_SYNC_BENCH_TABS", TABS).max(workspaces);
    for index in 0..workspaces {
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
    for index in 0..tabs - workspaces {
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
    for (rate, profile) in
        CHANGES_PER_SECOND.into_iter().flat_map(|rate| PROFILES.map(|profile| (rate, profile)))
    {
        let mut churn = Churn::new(0x5eed, rate, clock);
        let name = format!("{}@{rate}/s", profile.name);
        let at = lines.len();
        for case in ["cold", "warm"] {
            if case == "warm" {
                clock += AWAY_SECONDS;
                churn.until(&mux, clock);
            }
            for variant in VARIANTS {
                let mut link = Link::new(&mux, profile, variant, clock);
                let run = pages(&mut link, &mut churn, clock);
                clock += run.whole + 1.0;
                lines.push(line(&name, case, variant.name, &run));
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

/// The phone's `ListPageSizer` (cmux-next-ios `ListPageSizer.swift`), line for line: the
/// `page_bytes` a page after the first asks for, from the replies timed so far.
#[derive(Default)]
struct Sizer {
    rate: Option<f64>,
    last_arrival: Option<f64>,
    previous: Option<(usize, f64)>,
    largest: usize,
}

impl Sizer {
    const TARGET: f64 = 2.0;
    const GROWTH: usize = 4;

    fn note(&mut self, text_bytes: usize, asked: f64, arrived: f64) {
        let from = asked.max(self.last_arrival.unwrap_or(asked));
        self.last_arrival = Some(arrived.max(self.last_arrival.unwrap_or(arrived)));
        let seconds = arrived - from;
        if text_bytes == 0 || seconds <= 0.0 {
            return;
        }
        let (bytes, before) = self.previous.unwrap_or((0, 0.0));
        self.rate = Some((text_bytes + bytes) as f64 / (seconds + before));
        self.previous = Some((text_bytes, seconds));
        self.largest = self.largest.max(text_bytes);
    }

    fn page_bytes(&self, window: usize) -> Option<usize> {
        let share = self.rate? * Self::TARGET / window.max(1) as f64;
        let most = LIST_WORKSPACES_MAX_PAGE_BYTES
            .min(self.largest.max(LIST_WORKSPACES_PAGE_BYTES) * Self::GROWTH);
        let bytes = share.min(most as f64) as usize;
        (bytes > LIST_WORKSPACES_PAGE_BYTES).then_some(bytes)
    }

    fn rows(rows: usize, page_bytes: Option<usize>) -> usize {
        match page_bytes {
            Some(bytes) if bytes > LIST_WORKSPACES_PAGE_BYTES => {
                rows.max(rows * bytes / LIST_WORKSPACES_PAGE_BYTES)
            }
            _ => rows,
        }
    }
}

/// How the phone reads the pages after the first (`WholeListPages.swift` `snapshotList`).
#[derive(Clone, Copy)]
struct Reader {
    name: &'static str,
    /// Pages on their way at once (`WorkspaceSync.listWindow`); 1: each from the `next` before it.
    window: usize,
    /// Pages sized to the link (`page_bytes`).
    sized: bool,
}

/// The phone's bind read of the list: the first page with `snapshot: true`, then the rest of the
/// snapshot, `window` requests on their way at once (each for three quarters of the rows the
/// first page held, or as many more as its `page_bytes` is larger), a request the daemon cut
/// short followed by one for the rows it left out. No catch-up: a bind's read ends at its last
/// page (`catchUpLater`). Returns the run and the ids read, in order.
fn phone_read(link: &mut Link, churn: &mut Churn, start: f64, reader: Reader) -> (Run, Vec<u64>) {
    let ids = |reply: &Value| -> Vec<u64> {
        reply["workspaces"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|row| row["id"].as_u64())
            .collect()
    };
    let mut sizer = Sizer::default();
    let (first_rows, first) = link.send(
        churn,
        start,
        json!({"cmd": "list-workspaces", "known": {}, "limit": 100_000, "snapshot": true}),
    );
    sizer.note(link.last_text, start, first_rows);
    let snapshot = first["snapshot"].clone();
    assert!(snapshot.is_string(), "{first}");
    let total = first["total"].as_u64().unwrap() as usize;
    let mut read = ids(&first);
    let per_request = (read.len() * 3 / 4).max(1);
    let mut unasked = first.get("next").and_then(Value::as_u64).map_or(total, |next| next as usize);
    let mut again = Vec::<(usize, usize)>::new();
    // The requests on their way, in the order sent: the daemon answers a connection in order.
    let mut flying = std::collections::VecDeque::<(f64, f64, usize, usize, Value, usize)>::new();
    let mut now = first_rows;
    loop {
        while flying.len() < reader.window {
            let page_bytes = if reader.sized { sizer.page_bytes(reader.window) } else { None };
            let (after, limit) = if let Some(cut) = again.pop() {
                cut
            } else if unasked < total {
                let rows =
                    if reader.window == 1 { 100_000 } else { Sizer::rows(per_request, page_bytes) };
                let limit = rows.min(total - unasked);
                unasked += limit;
                (unasked - limit, limit)
            } else {
                break;
            };
            let mut request = json!({"cmd": "list-workspaces", "limit": limit, "after": after,
                                     "snapshot": snapshot});
            if let Some(bytes) = page_bytes {
                request["page_bytes"] = json!(bytes);
            }
            let (lands, reply) = link.send(churn, now, request);
            flying.push_back((lands, now, after, limit, reply, link.last_text));
        }
        let Some((lands, asked, after, limit, reply, text)) = flying.pop_front() else { break };
        now = lands;
        sizer.note(text, asked, lands);
        assert!(reply.get("snapshot_expired").is_none(), "{reply}");
        let got = ids(&reply);
        assert!(!got.is_empty(), "{reply}");
        if got.len() < limit {
            again.push((after + got.len(), limit - got.len()));
        }
        // One page at a time: the rest starts where this page ended.
        if reader.window == 1 {
            again.clear();
            unasked = after + got.len();
        }
        read.extend(got);
    }
    assert_eq!(read.len(), total, "{}", reader.name);
    let run = Run {
        rtt: link.profile.rtt,
        bits_per_second: link.profile.bits_per_second,
        first_rows: first_rows - start,
        whole: now - start,
        bytes_down: link.bytes_down,
        text_down: link.text_down,
        replies: link.replies,
        server: link.server,
        deflating: link.deflating,
        inflating: link.inflating,
    };
    (run, read)
}

/// The phone's list read with its pages as they were and sized to the link
/// (`list-workspaces-page-bytes-v1`), per link profile, at 1,000, 1,500 and 3,500 workspaces.
#[test]
fn list_page_bytes_bench() {
    if std::env::var("CMUX_LIST_SYNC_BENCH").ok().as_deref() != Some("1") {
        return;
    }
    const READERS: [Reader; 3] = [
        // One page per round trip: the phone before its pages went out six at once.
        Reader { name: "serial", window: 1, sized: false },
        // The phone today.
        Reader { name: "before", window: 6, sized: false },
        Reader { name: "after", window: 6, sized: true },
    ];
    let profiles = [
        PROFILES[0],
        PROFILES[1],
        PROFILES[2],
        Profile { name: "relay-8mbit", rtt: 0.300, bits_per_second: 8e6 },
        PROFILES[3],
        PROFILES[4],
    ];
    let root = std::env::temp_dir().join(format!(
        "cmux-list-page-bytes-bench-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    let mux = open(&root);
    let variant = Variant {
        name: "snapshot+slim+deflate",
        shape: RowShape::Slim,
        deflate: true,
        snapshot: true,
    };
    let mut lines = Vec::new();
    let mut have = 0;
    let mut clock = 0.0;
    for workspaces in [1_000usize, 1_500, 3_500] {
        for index in have..workspaces {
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
                    ws.screens
                        .first()
                        .and_then(|screen| screen.root.pane_ids_vec().first().copied())
                })
                .collect::<Vec<_>>()
        });
        // 3,500 tabs on 1,500 workspaces, as the bench above: four more tabs on every third.
        for index in have * 4 / 3..workspaces * 4 / 3 {
            mux.new_tab_as(
                &crate::Actor::Daemon,
                Some(panes[index % panes.len()]),
                None,
                Some((80, 24)),
            )
            .unwrap();
        }
        have = workspaces;
        for profile in profiles {
            // A Mac at rest: the same list under each reader.
            let mut churn = Churn::new(0x5eed, 1e-9, f64::MAX);
            let mut expected = None::<Vec<u64>>;
            for reader in READERS {
                // The fastest of three reads: the daemon's time is this machine's.
                let mut best = None::<Run>;
                for _ in 0..3 {
                    let mut link = Link::new(&mux, profile, variant, clock);
                    let (run, read) = phone_read(&mut link, &mut churn, clock, reader);
                    clock += run.whole + 1.0;
                    // Every reader reads the same list, each workspace once, in the same order.
                    match &expected {
                        Some(expected) => assert_eq!(&read, expected, "{}", reader.name),
                        None => expected = Some(read),
                    }
                    if best.as_ref().is_none_or(|best| run.whole < best.whole) {
                        best = Some(run);
                    }
                }
                let run = best.unwrap();
                lines.push(format!(
                    "LIST-PAGE-BYTES-BENCH {workspaces} workspaces {} ({:.0} ms, {} kbit/s) {}: {} pages, {} bytes down ({} text), first rows {:.3} s, whole list {:.3} s (daemon {:.3} s, deflate {:.3} s, inflate {:.3} s)",
                    profile.name,
                    profile.rtt * 1e3,
                    profile.bits_per_second / 1e3,
                    reader.name,
                    run.replies,
                    run.bytes_down,
                    run.text_down,
                    run.first_rows,
                    run.whole,
                    run.server,
                    run.deflating,
                    run.inflating
                ));
                eprintln!("{}", lines.last().unwrap());
            }
        }
    }
    if let Ok(dir) = std::env::var("FAST_CHECKS_OUT") {
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(Path::new(&dir).join("list-page-bytes-bench.txt"), lines.join("\n") + "\n")
            .unwrap();
    }
    mux.shutdown();
    drop(mux);
    let _ = std::fs::remove_dir_all(&root);
}
