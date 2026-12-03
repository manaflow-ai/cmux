//! The phone's `paged_window` against the daemon's own window rules: this test compiles the
//! daemon's `list_window.rs` (std only) beside the phone's crate, so the phone's requests are
//! answered by the daemon's real `compose`, with the reply written as the wire carries it, and the
//! phone applies it. Nothing here is a copy of the daemon's rules: a change to them that the phone
//! does not follow fails here.
//!
//! It checks, after every reply:
//! - the phone's prefix is the list's first `count` ids, none twice, and its sticky rows are the
//!   daemon's;
//! - the list's own order, rebuilt only from each reply's edits and page (as PagedList applies
//!   them), is the phone's drawn order;
//! - every row the request listed that is still held has the daemon's current digest, unless the
//!   reply named it stale (and then the next read brings it);
//! - the reader's rows never left.
//!
//! The daemon's chunk hashes, digests and chunk cut are also compared with the phone's directly.
//! Transcripts (requests, replies and the state after each) are kept beside the Swift adapter's
//! tests, which replay them too; `transcripts_are_current` says how to record them again.

// The daemon's file compiles its own tests in too ("../../../../../cmux-tui/crates/cmux-tui-core/src/server/list_window_tests.rs"
// and "../../../../../cmux-tui/crates/cmux-tui-core/src/server/list_window_chunk_tests.rs"), so a change to any of
// the three runs this workspace's tests.
#[allow(dead_code, unused_imports, clippy::all, clippy::pedantic, clippy::nursery)]
// The daemon's files keep cmux-tui's formatting (its rustfmt.toml), not this workspace's.
#[rustfmt::skip]
#[path = "../../../../../cmux-tui/crates/cmux-tui-core/src/server/list_window.rs"]
mod daemon;

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use cmux_mobile_paging::edits;
use cmux_mobile_paging::paged_window::{Config, Outcome, PagedWindow, ReadKind, Want};
use cmux_mobile_paging::wire;
use serde_json::{Map, Value, json};

/// A tiny deterministic generator.
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }

    fn below(&mut self, n: usize) -> usize {
        if n == 0 { 0 } else { (self.next() % n as u64) as usize }
    }
}

// MARK: The daemon's side

/// The list the daemon serves: workspace ids in order, each with a content version and maybe a
/// sticky reason.
struct List {
    order: Vec<String>,
    version: HashMap<String, u64>,
    why: HashMap<String, &'static str>,
    next_id: u64,
    /// Each body's padding, so some replies run past the 256 KiB budget.
    pad: usize,
}

impl List {
    fn new(rows: usize, pad: usize) -> Self {
        let mut list =
            Self { order: Vec::new(), version: HashMap::new(), why: HashMap::new(), next_id: 0, pad };
        for _ in 0..rows {
            let id = list.fresh();
            list.order.push(id);
        }
        list
    }

    fn fresh(&mut self) -> String {
        self.next_id += 1;
        let id = format!("ws_{:032x}", self.next_id.wrapping_mul(0x9e37_79b9_7f4a_7c15));
        self.version.insert(id.clone(), 0);
        id
    }

    /// The row as the daemon builds it for the wire.
    fn row(&self, id: &str) -> Value {
        let version = self.version.get(id).copied().unwrap_or_default();
        json!({"resource_id": id, "title": format!("workspace {version}"), "pad": " ".repeat(self.pad)})
    }

    fn build(&self, id: &str) -> Vec<u8> {
        serde_json::to_vec(&self.row(id)).expect("a row")
    }

    fn digest_of(&self, id: &str) -> u64 {
        wire::fnv1a(&self.build(id))
    }

    /// The sticky rows' places in the daemon's order: Needs You, then Pinned, each in list order.
    fn sticky_places(&self) -> Vec<usize> {
        let mut places: Vec<(u8, usize)> = self
            .order
            .iter()
            .enumerate()
            .filter_map(|(at, id)| match self.why.get(id) {
                Some(&"needs_you") => Some((0, at)),
                Some(_) => Some((1, at)),
                None => None,
            })
            .collect();
        places.sort_unstable();
        places.into_iter().map(|(_, at)| at).take(200).collect()
    }

    fn sticky_pairs(&self) -> Vec<(String, String)> {
        self.sticky_places()
            .into_iter()
            .map(|at| (self.order[at].clone(), self.why[&self.order[at]].to_owned()))
            .collect()
    }

    fn sticky_digest(&self) -> u64 {
        wire::fnv1a(json!(self.sticky_pairs()).to_string().as_bytes())
    }

    /// One random change: arrivals (top, middle, end), a removal, a move, an edit, a row becoming
    /// or ending sticky.
    fn change(&mut self, rng: &mut Rng) {
        let len = self.order.len();
        match rng.below(9) {
            0 => {
                let id = self.fresh();
                self.order.insert(0, id);
            }
            1 => {
                let id = self.fresh();
                self.order.insert(rng.below(len + 1), id);
            }
            2 => {
                let id = self.fresh();
                self.order.push(id);
            }
            3 if len > 1 => {
                let id = self.order.remove(rng.below(len));
                self.why.remove(&id);
            }
            4 if len > 1 => {
                let id = self.order.remove(rng.below(len));
                self.order.insert(rng.below(len), id);
            }
            5 | 6 if len > 0 => {
                let id = self.order[rng.below(len)].clone();
                *self.version.entry(id).or_default() += 1;
            }
            _ if len > 0 => {
                let id = self.order[rng.below(len)].clone();
                if self.why.remove(&id).is_none() {
                    self.why.insert(id, if rng.below(2) == 0 { "needs_you" } else { "pinned" });
                }
            }
            _ => {}
        }
    }

    /// The daemon's answer to the phone's `window` request: parsed as the daemon will, composed by
    /// the daemon's own rules, and written as the wire carries it.
    fn serve(&self, request: &Value) -> String {
        let text = |value: &Value| value.as_str().map(str::to_owned);
        let held = daemon::Held {
            count: request["count"].as_u64().expect("count") as usize,
            anchor: text(&request["anchor"]),
            complete: request["complete"].as_bool().expect("complete"),
            total: request.get("total").and_then(Value::as_u64).map(|total| total as usize),
        };
        let keep = request.get("keep").map(|keep| daemon::Keep {
            focus: text(&keep["focus"]),
            through: text(&keep["through"]),
            below: keep["below"].as_u64().expect("below") as usize,
        });
        let chunks: Vec<daemon::Chunk> = request["prefix"]
            .as_array()
            .expect("prefix")
            .iter()
            .map(|chunk| daemon::Chunk {
                first: text(&chunk[0]).expect("first"),
                last: text(&chunk[1]).expect("last"),
                rows: chunk[2].as_u64().expect("rows") as usize,
                hash: daemon::parse_digest(chunk[3].as_str().expect("hash")).expect("hex"),
            })
            .collect();
        let rows: Vec<(String, Option<u64>)> = request["rows"]
            .as_array()
            .expect("rows")
            .iter()
            .map(|row| (text(&row[0]).expect("id"), row[1].as_str().and_then(daemon::parse_digest)))
            .collect();
        assert!(rows.len() <= daemon::MAX_ROWS, "the phone listed {} rows", rows.len());
        assert!(chunks.len() <= daemon::MAX_CHUNKS);
        let digest = |key: &str| request.get(key).and_then(Value::as_str).and_then(daemon::parse_digest);
        let order: Vec<&str> = self.order.iter().map(String::as_str).collect();
        let sticky = self.sticky_places();
        let sticky_digest = self.sticky_digest();
        let listing = daemon::Listing {
            order: &order,
            sticky: &sticky,
            needed: &[],
            keyed_end: None,
            sticky_digest,
            groups_digest: 7,
        };
        let ask = daemon::Ask {
            limit: request["limit"].as_u64().expect("limit") as usize,
            held: &held,
            keep: keep.as_ref(),
            chunks: &chunks,
            rows: &rows,
            sticky_digest: digest("sticky_digest"),
            groups_digest: digest("groups_digest"),
        };
        let composed = daemon::compose(&listing, &ask, |_| false, |at| self.build(order[at]));
        let mut window = Map::new();
        if composed.unchanged {
            window.insert("unchanged".into(), json!(true));
            return json!({"workspaces": [], "window": window}).to_string();
        }
        if let Some(segments) = &composed.segments {
            let parts: Vec<Value> = segments
                .iter()
                .map(|segment| match segment {
                    daemon::Segment::Chunks { from, to } => json!({"c": [from, to]}),
                    daemon::Segment::Ids(ids) => json!({"ids": ids}),
                })
                .collect();
            window.insert("prefix".into(), Value::Array(parts));
        }
        let bodies: Vec<Value> = composed
            .bodies
            .iter()
            .map(|body| {
                let Value::Object(mut row) = serde_json::from_slice(&body.bytes).expect("a row") else {
                    panic!("a row is an object")
                };
                row.insert("digest".into(), json!(daemon::digest_text(body.digest)));
                row.insert("place".into(), json!(body.place.wire()));
                Value::Object(row)
            })
            .collect();
        window.insert("rows".into(), Value::Array(bodies));
        if !composed.stale.is_empty() {
            let stale: Vec<&str> = composed.stale.iter().map(|at| order[*at]).collect();
            window.insert("stale".into(), json!(stale));
        }
        if !composed.left.is_empty() {
            let left: Vec<Value> = composed.left.iter().map(|(id, why)| json!([id, why.wire()])).collect();
            window.insert("left".into(), Value::Array(left));
        }
        if composed.sticky_changed {
            let sticky: Vec<Value> = self.sticky_pairs().iter().map(|(id, why)| json!([id, why])).collect();
            window.insert("sticky".into(), Value::Array(sticky));
            window.insert("sticky_digest".into(), json!(daemon::digest_text(sticky_digest)));
        }
        if composed.groups_changed {
            window.insert("groups".into(), json!([]));
            window.insert("groups_digest".into(), json!(daemon::digest_text(7)));
        }
        window.insert("count".into(), json!(composed.count));
        if composed.count > 0 {
            window.insert("anchor".into(), json!(order[composed.count - 1]));
        }
        window.insert("more".into(), json!(composed.count < composed.total));
        window.insert("total".into(), json!(composed.total));
        window.insert("registry_id".into(), json!("reg"));
        json!({"workspaces": [], "window": window}).to_string()
    }
}

// MARK: The phone's side

/// The phone: its window, and its list as PagedList holds it (rebuilt only from edits and pages).
struct Phone {
    window: PagedWindow,
    list: Vec<String>,
    position: u64,
}

/// One read as the phone made it.
struct Step {
    kind: ReadKind,
    reader: Option<String>,
    request: Value,
    reply: String,
    listed: Vec<String>,
    stale: HashSet<String>,
    next: Want,
    through: Option<String>,
    focus: Option<String>,
    below: usize,
}

impl Phone {
    fn new() -> Self {
        Self { window: PagedWindow::new(Config::workspaces()), list: Vec::new(), position: 0 }
    }

    fn read(&mut self, daemon: &List, kind: ReadKind, reader: Option<String>) -> Option<Step> {
        self.window.reading(reader.as_deref());
        self.position += 1;
        let read = self.window.begin(kind, self.position, self.position * 100)?;
        let reply = daemon.serve(&read.window);
        let applied = self.window.apply(read.seq, &reply);
        assert!(matches!(applied.outcome, Outcome::Applied | Outcome::Unchanged), "{:?}", applied.outcome);
        assert_eq!(applied.position, self.position);
        edits::apply(&mut self.list, &applied.edits, &applied.page);
        let keep = &read.window["keep"];
        let reply_window: Value = serde_json::from_str::<Value>(&reply).expect("json")["window"].clone();
        Some(Step {
            kind: read.kind,
            reader,
            listed: read.window["rows"]
                .as_array()
                .expect("rows")
                .iter()
                .map(|row| row[0].as_str().unwrap().to_owned())
                .collect(),
            stale: reply_window
                .get("stale")
                .and_then(Value::as_array)
                .map(|ids| ids.iter().map(|id| id.as_str().unwrap().to_owned()).collect())
                .unwrap_or_default(),
            next: applied.next,
            through: keep.get("through").and_then(Value::as_str).map(str::to_owned),
            focus: keep.get("focus").and_then(Value::as_str).map(str::to_owned),
            below: keep.get("below").and_then(Value::as_u64).unwrap_or(0) as usize,
            request: read.window,
            reply,
        })
    }

    /// The invariants after a reply.
    fn check(&self, daemon: &List, step: &Step, at: &str) {
        let count = self.window.count();
        assert_eq!(
            self.window.prefix(),
            &daemon.order[..count],
            "{at}: the prefix is not the list's first {count}"
        );
        assert_eq!(self.window.sticky(), daemon.sticky_pairs(), "{at}: the sticky rows");
        assert_eq!(self.list, self.window.drawn(), "{at}: the list's edits did not reach the drawn order");
        let unique: HashSet<&String> = self.list.iter().collect();
        assert_eq!(unique.len(), self.list.len(), "{at}: a row twice");
        let sticky: HashSet<String> = daemon.sticky_pairs().into_iter().map(|(id, _)| id).collect();
        let mut drawn: Vec<String> = daemon.sticky_pairs().into_iter().map(|(id, _)| id).collect();
        drawn.extend(daemon.order[..count].iter().filter(|id| !sticky.contains(*id)).cloned());
        assert_eq!(self.list, drawn, "{at}: sticky first, then the prefix without them");
        for id in &step.listed {
            if self.window.place_of(id).is_none() || step.stale.contains(id) {
                continue;
            }
            assert_eq!(self.window.digest(id), Some(daemon.digest_of(id)), "{at}: {id} is not current");
        }
        let place =
            |id: &Option<String>| id.as_ref().and_then(|id| daemon.order.iter().position(|row| row == id));
        if let Some(through) = place(&step.through) {
            assert!(count > through, "{at}: the reader's rows left");
        } else if let Some(focus) = place(&step.focus) {
            assert!(
                count >= (focus + 1 + step.below).min(daemon.order.len()),
                "{at}: the reader's rows left"
            );
        }
    }
}

fn kinds(rng: &mut Rng) -> ReadKind {
    match rng.below(6) {
        0 | 1 => ReadKind::Page,
        2 | 3 => ReadKind::Check,
        4 => ReadKind::Band,
        _ => ReadKind::Refresh,
    }
}

// MARK: Tests

/// The phone's hashes, digests and chunk cut are the daemon's, over real and odd ids.
#[test]
fn the_phone_hashes_and_cuts_like_the_daemon() {
    let mut rng = Rng(0xfeed_beef_1234_5678);
    for size in [0, 1, 63, 64, 65, 128, 1_000] {
        let ids: Vec<String> = (0..size)
            .map(|n| match rng.below(3) {
                0 => format!("ws_{:032x}", rng.next()),
                1 => format!("n{n}-é✓"),
                _ => String::new(),
            })
            .collect();
        let refs: Vec<&str> = ids.iter().map(String::as_str).collect();
        let theirs = daemon::chunks_of(&refs);
        let ours = wire::chunks_of(&ids);
        assert_eq!(theirs.len(), ours.len());
        for (theirs, ours) in theirs.iter().zip(&ours) {
            assert_eq!(
                (&theirs.first, &theirs.last, theirs.rows, theirs.hash),
                (&ours.first, &ours.last, ours.rows, ours.hash)
            );
        }
        assert_eq!(daemon::ids_hash(refs.iter().copied()), wire::ids_hash(refs.iter().copied()));
        for id in &ids {
            assert_eq!(daemon::digest(id.as_bytes()), wire::fnv1a(id.as_bytes()));
        }
    }
    for value in [0, 1, u64::MAX, 0xdead_beef] {
        assert_eq!(daemon::digest_text(value), wire::digest_text(value));
        assert_eq!(
            daemon::parse_digest(&wire::digest_text(value)),
            wire::parse_digest(&daemon::digest_text(value))
        );
    }
    for text in ["", "g", "00000000000000000", "ABCDEF", "+1"] {
        assert_eq!(daemon::parse_digest(text), wire::parse_digest(text), "{text:?}");
    }
}

/// WS-PAGE-4 and WS-PAGE-26 on the phone: pages, checks, band reads and refreshes under churn
/// (arrivals, removals, moves, edits, sticky entry and exit), some with bodies large enough to go
/// stale; after every reply the phone holds exactly the window and its list matches it.
#[test]
fn the_phone_holds_exactly_the_window_under_churn() {
    for seed in 1..=12_u64 {
        let mut rng = Rng(seed.wrapping_mul(0x9e37_79b9_7f4a_7c15) | 1);
        let pad = if seed % 3 == 0 { 8 * 1024 } else { 40 };
        let mut daemon = List::new(30 + rng.below(400), pad);
        let mut phone = Phone::new();
        for step in 0..120 {
            for _ in 0..rng.below(6) {
                daemon.change(&mut rng);
            }
            let reader = (!phone.list.is_empty()).then(|| phone.list[rng.below(phone.list.len())].clone());
            let kind = kinds(&mut rng);
            let Some(read) = phone.read(&daemon, kind, reader.clone()) else { continue };
            phone.check(&daemon, &read, &format!("seed {seed} step {step} {:?}", read.kind));
            if read.next.read.is_some() {
                // A stale body or a queued check comes back on the next read, nothing changed between.
                let again = phone.read(&daemon, ReadKind::Check, reader).expect("a read");
                phone.check(&daemon, &again, &format!("seed {seed} step {step} again"));
            }
        }
    }
}

/// WS-PAGE-3 and WS-PAGE-21: 4,096 workspaces walk once, in order, a page at a time, the deepest
/// request stays small, and a quiet check is `unchanged`.
#[test]
fn the_phone_walks_the_most_workspaces() {
    let daemon = List::new(4_096, 400);
    let mut phone = Phone::new();
    let mut largest = 0;
    let mut pages = 0;
    while !phone.window.loaded() || phone.window.more() {
        let reader = phone.list.last().cloned();
        let read = phone.read(&daemon, ReadKind::Page, reader).expect("a read");
        phone.check(&daemon, &read, &format!("page {pages}"));
        largest = largest.max(read.request.to_string().len());
        pages += 1;
        assert!(pages < 200, "the walk does not end");
    }
    assert_eq!(phone.list, daemon.order);
    assert!(largest <= 24 * 1024, "the deepest request took {largest} bytes");
    // The band near the end is checked once, then a quiet check is unchanged.
    let reader = Some(daemon.order[3_000].clone());
    phone.read(&daemon, ReadKind::Check, reader.clone()).expect("a read");
    let quiet = phone.read(&daemon, ReadKind::Check, reader).expect("a read");
    assert_eq!(quiet.reply, json!({"workspaces": [], "window": {"unchanged": true}}).to_string());
}

/// WS-PAGE-6: bursts of 65 to 500 arrivals above a reader 300 rows deep take nothing on screen or
/// in the read-ahead away; the arrivals come as one insert above, and the reader's row keeps its
/// place in the list (it moves down by the burst in the order, never off the list).
#[test]
fn bursts_above_the_reader_take_nothing_away() {
    for burst in [65, 128, 250, 500] {
        let mut daemon = List::new(1_000, 200);
        let mut phone = Phone::new();
        while phone.window.count() < 600 {
            let reader = phone.list.last().cloned();
            phone.read(&daemon, ReadKind::Page, reader).expect("a read");
        }
        let focus = phone.list[300].clone();
        phone.read(&daemon, ReadKind::Check, Some(focus.clone())).expect("a read");
        let through = phone.window.prefix()[399].clone();
        let before = phone.list.clone();
        let arrivals: Vec<String> = (0..burst).map(|_| daemon.fresh()).collect();
        for id in arrivals.iter().rev() {
            daemon.order.insert(0, id.clone());
        }
        let read = phone.read(&daemon, ReadKind::Check, Some(focus.clone())).expect("a read");
        phone.check(&daemon, &read, &format!("burst {burst}"));
        assert!(phone.list.contains(&through), "burst {burst}: the read-ahead left");
        assert_eq!(phone.list.iter().position(|id| *id == focus), Some(300 + burst));
        // Every row through the read-ahead is still held, and the rows still held keep their order.
        let now: HashSet<&String> = phone.list.iter().collect();
        let was: HashSet<&String> = before.iter().collect();
        assert!(
            before[..400].iter().all(|id| now.contains(id)),
            "burst {burst}: a row through the read-ahead left"
        );
        let kept: Vec<&String> = phone.list.iter().filter(|id| was.contains(id)).collect();
        let expected: Vec<&String> = before.iter().filter(|id| now.contains(id)).collect();
        assert_eq!(kept, expected, "burst {burst}: held rows moved");
    }
}

/// WS-PAGE-32 with the daemon: the phone moves a held row into Needs You at once; the daemon's
/// next reply agrees, so the list sees no second move (no flicker). Leaving is the same.
#[test]
fn local_needs_you_matches_the_daemons_answer() {
    let mut daemon = List::new(50, 40);
    let mut phone = Phone::new();
    phone.read(&daemon, ReadKind::Page, None).expect("a read");
    let row = daemon.order[20].clone();
    daemon.why.insert(row.clone(), "needs_you");
    let (moves, want) = phone.window.needs_you(&row, true);
    edits::apply(&mut phone.list, &moves, &[]);
    assert_eq!(phone.list[0], row);
    assert_eq!(want.read, Some(ReadKind::Check));
    let before = phone.list.clone();
    let read = phone.read(&daemon, ReadKind::Check, None).expect("a read");
    phone.check(&daemon, &read, "entered");
    assert_eq!(phone.list, before, "the daemon's answer moved the row again");
    daemon.why.remove(&row);
    let (moves, _) = phone.window.needs_you(&row, false);
    edits::apply(&mut phone.list, &moves, &[]);
    let before = phone.list.clone();
    let read = phone.read(&daemon, ReadKind::Check, None).expect("a read");
    phone.check(&daemon, &read, "left");
    assert_eq!(phone.list, before, "the daemon's answer moved the row again");
}

// MARK: Transcripts

/// One recorded read: the reader, the request the phone sent, the daemon's reply, and the phone's
/// state after it.
fn record_step(step: &Step, phone: &Phone) -> Value {
    json!({
        "kind": format!("{:?}", step.kind),
        "reader": step.reader,
        "request": step.request,
        "reply": serde_json::from_str::<Value>(&step.reply).expect("json"),
        "after": {
            "drawn": phone.window.drawn(),
            "count": phone.window.count(),
            "digests": phone.window.drawn().iter().map(|id| json!([id, phone.window.digest(id).map(wire::digest_text)])).collect::<Vec<_>>(),
        },
    })
}

/// The scenarios the transcripts record, from the daemon's own tests' cases: a first window and
/// pages, a quiet check, a changed row, sticky rows entering, rows leaving, a complete list growing
/// at its end, a burst above the reader, and bodies past the budget.
fn scenarios() -> Vec<(&'static str, Vec<Value>)> {
    let mut out = Vec::new();
    {
        let mut daemon = List::new(150, 40);
        let mut phone = Phone::new();
        let mut steps = Vec::new();
        let mut take = |phone: &mut Phone, daemon: &List, kind, reader: Option<String>| {
            let step = phone.read(daemon, kind, reader).expect("a read");
            steps.push(record_step(&step, phone));
        };
        take(&mut phone, &daemon, ReadKind::Page, None);
        take(&mut phone, &daemon, ReadKind::Page, Some(daemon.order[39].clone()));
        take(&mut phone, &daemon, ReadKind::Check, Some(daemon.order[10].clone()));
        take(&mut phone, &daemon, ReadKind::Check, Some(daemon.order[10].clone()));
        let edited = daemon.order[12].clone();
        *daemon.version.get_mut(&edited).expect("a row") += 1;
        take(&mut phone, &daemon, ReadKind::Check, Some(daemon.order[10].clone()));
        let far = daemon.order[140].clone();
        daemon.why.insert(far, "needs_you");
        let pinned = daemon.order[3].clone();
        daemon.why.insert(pinned, "pinned");
        take(&mut phone, &daemon, ReadKind::Check, Some(daemon.order[10].clone()));
        daemon.order.remove(5);
        daemon.order.remove(30);
        for _ in 0..70 {
            let id = daemon.fresh();
            daemon.order.insert(0, id);
        }
        take(&mut phone, &daemon, ReadKind::Check, Some(daemon.order[80].clone()));
        take(&mut phone, &daemon, ReadKind::Page, Some(daemon.order[150].clone()));
        out.push(("workspaces-churn", steps));
    }
    {
        let mut daemon = List::new(3, 40);
        let mut phone = Phone::new();
        let mut steps = Vec::new();
        let step = phone.read(&daemon, ReadKind::Page, None).expect("a read");
        steps.push(record_step(&step, &phone));
        let id = daemon.fresh();
        daemon.order.push(id);
        let step = phone.read(&daemon, ReadKind::Check, None).expect("a read");
        steps.push(record_step(&step, &phone));
        out.push(("complete-list-grows", steps));
    }
    {
        let mut daemon = List::new(80, 6 * 1024);
        let mut phone = Phone::new();
        let mut steps = Vec::new();
        let step = phone.read(&daemon, ReadKind::Page, None).expect("a read");
        steps.push(record_step(&step, &phone));
        let step = phone.read(&daemon, ReadKind::Page, Some(daemon.order[30].clone())).expect("a read");
        steps.push(record_step(&step, &phone));
        for id in daemon.order.clone() {
            *daemon.version.get_mut(&id).expect("a row") += 1;
        }
        let step = phone.read(&daemon, ReadKind::Check, Some(daemon.order[30].clone())).expect("a read");
        steps.push(record_step(&step, &phone));
        let step = phone.read(&daemon, ReadKind::Check, Some(daemon.order[30].clone())).expect("a read");
        steps.push(record_step(&step, &phone));
        out.push(("bodies-past-the-budget", steps));
    }
    out
}

/// One scenario as a transcript.
fn transcript(steps: Vec<Value>) -> Value {
    json!({
        "format": "list-window-transcript-v1",
        "client": "cmux-mobile-paging",
        "list": "workspaces",
        "id_key": "resource_id",
        "layout": "sticky_first",
        "steps": steps,
    })
}

/// The transcripts' folder: the Swift adapter's tests replay the same files
/// (`CmuxMobilePagingTests`), so both sides read one copy.
fn fixtures() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../CmuxMobileKit/Tests/CmuxMobilePagingTests/Fixtures")
}

/// A scenario's transcript as it is written: one compact line a step.
fn transcript_text(steps: &[Value]) -> String {
    let Value::Object(mut head) = transcript(Vec::new()) else { unreachable!() };
    head.remove("steps");
    let lines: Vec<String> = steps.iter().map(Value::to_string).collect();
    let head = Value::Object(head).to_string();
    format!("{},\n\"steps\": [\n{}\n]}}\n", &head[..head.len() - 1], lines.join(",\n"))
}

/// The recorded transcripts are what the phone and the daemon do now. A change to either that
/// moves them (an intended one) records them again: `PAGING_RECORD_DIR=<that folder> cargo test -p
/// cmux-mobile-paging --test daemon_parity transcripts_are_current`, then the Swift replay checks
/// the adapter against the new ones.
#[test]
fn transcripts_are_current() {
    let dir = std::env::var_os("PAGING_RECORD_DIR").map(PathBuf::from);
    for (name, steps) in scenarios() {
        let text = transcript_text(&steps);
        let file = format!("{name}.json");
        if let Some(dir) = &dir {
            std::fs::create_dir_all(dir).expect("a directory");
            std::fs::write(dir.join(&file), &text).expect("written");
            continue;
        }
        // The budget scenario is too large to keep (about 1 MB); it replays in memory below.
        let Ok(kept) = std::fs::read_to_string(fixtures().join(&file)) else { continue };
        assert!(
            kept == text,
            "{file} is not what the phone and the daemon do now; record it again (see this test)"
        );
    }
}

/// Every scenario, recorded and read back through its JSON, replays to the same state; so do
/// the kept transcripts and any the daemon's side records in `cmux-tui/spec/fixtures/list-window/`.
#[test]
fn transcripts_replay_to_the_same_state() {
    for (name, steps) in scenarios() {
        let text = transcript(steps).to_string();
        replay(Path::new(name), &serde_json::from_str(&text).expect("json"));
    }
    let daemon_side =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../../cmux-tui/spec/fixtures/list-window");
    let dirs = [fixtures(), daemon_side];
    let mut replayed = 0;
    for dir in dirs {
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        let mut files: Vec<PathBuf> = entries.filter_map(Result::ok).map(|entry| entry.path()).collect();
        files.sort();
        for file in files.into_iter().filter(|file| file.extension().is_some_and(|ext| ext == "json")) {
            let transcript: Value =
                serde_json::from_str(&std::fs::read_to_string(&file).expect("read")).expect("json");
            if transcript["format"] != json!("list-window-transcript-v1") {
                continue;
            }
            replay(&file, &transcript);
            replayed += 1;
        }
    }
    assert!(replayed >= 2, "only {replayed} transcripts on disk");
}

/// A fresh phone, given each step's reader, sends the step's request (when the phone recorded
/// it) and, given the recorded reply, reaches the recorded state.
fn replay(file: &Path, transcript: &Value) {
    let mut config = Config::workspaces();
    config.id_key = transcript["id_key"].as_str().expect("id_key").to_owned();
    if transcript["layout"] == json!("prefix") {
        config.layout = cmux_mobile_paging::paged_window::Layout::Prefix;
    }
    let ours = transcript["client"] == json!("cmux-mobile-paging");
    let mut phone = PagedWindow::new(config);
    let mut list: Vec<String> = Vec::new();
    for (index, step) in transcript["steps"].as_array().expect("steps").iter().enumerate() {
        let at = format!("{} step {index}", file.display());
        let kind = match step["kind"].as_str().unwrap_or("Check") {
            "Band" => ReadKind::Band,
            "Page" => ReadKind::Page,
            "Refresh" => ReadKind::Refresh,
            "First" => ReadKind::First,
            _ => ReadKind::Check,
        };
        phone.reading(step["reader"].as_str());
        let read = phone.begin(kind, index as u64, 0).expect("a read");
        if ours {
            assert_eq!(read.window, step["request"], "{at}: the request");
        }
        let applied = phone.apply(read.seq, &step["reply"].to_string());
        assert!(
            matches!(applied.outcome, Outcome::Applied | Outcome::Unchanged),
            "{at}: {:?}",
            applied.outcome
        );
        edits::apply(&mut list, &applied.edits, &applied.page);
        assert_eq!(list, phone.drawn(), "{at}: the list's edits");
        let after = &step["after"];
        if !after["drawn"].is_null() {
            assert_eq!(json!(phone.drawn()), after["drawn"], "{at}: drawn");
        }
        if !after["count"].is_null() {
            assert_eq!(json!(phone.count()), after["count"], "{at}: count");
        }
        if !after["digests"].is_null() {
            let digests: Vec<Value> =
                phone.drawn().iter().map(|id| json!([id, phone.digest(id).map(wire::digest_text)])).collect();
            assert_eq!(json!(digests), after["digests"], "{at}: digests");
        }
    }
}
