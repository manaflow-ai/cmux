use super::*;
use crate::session_identity::SessionReceipt;

fn row(peer: &str, mux: &str, status: &str) -> (String, RemoteSession) {
    let receipt = SessionReceipt::new(peer, mux, None, 0);
    let summary = json!({"sessionId": mux, "peer": peer, "status": status});
    (receipt.qualified_id(), RemoteSession { peer: peer.into(), summary: summary.into(), receipt })
}

fn keys_of(rows: &RemoteRows, peer: &str) -> Vec<String> {
    let mut keys: Vec<String> = rows.of_peer(peer).map(|(key, _)| key.clone()).collect();
    keys.sort();
    keys
}

#[test]
fn the_peer_index_follows_every_write() {
    let mut rows = RemoteRows::default();
    for (peer, mux) in [("a", "s1"), ("a", "s2"), ("b", "s1")] {
        let (key, r) = row(peer, mux, "running");
        rows.insert(key, r);
    }
    assert_eq!(keys_of(&rows, "a"), ["a/s1", "a/s2"]);
    assert_eq!(keys_of(&rows, "b"), ["b/s1"]);
    assert_eq!(rows.find_mux("b", "s1").map(|(k, _)| k.as_str()), Some("b/s1"));
    assert!(rows.find_mux("b", "s2").is_none());
    assert!(rows.find_mux("c", "s1").is_none());
    assert_eq!(rows.peer_counts(), HashMap::from([("a".into(), 2), ("b".into(), 1)]));

    // A row put back under its key replaces it once.
    let (key, r) = row("a", "s1", "ready");
    rows.insert(key, r);
    assert_eq!(keys_of(&rows, "a"), ["a/s1", "a/s2"]);
    assert_eq!(rows.find_mux("a", "s1").unwrap().1.summary.status(), Some("ready"));

    rows.take("a/s1");
    assert!(rows.find_mux("a", "s1").is_none());
    assert_eq!(keys_of(&rows, "a"), ["a/s2"]);

    rows.retain(|_, r| r.peer != "b");
    assert!(!rows.has_peer("b"));
    assert!(rows.find_mux("b", "s1").is_none());

    let stale = rows.mark_peer_stale("a", Some(5));
    assert_eq!(stale.len(), 1);
    assert_eq!(keys_of(&rows, "a"), ["a/s2"]);

    let taken = rows.take_peer("a");
    assert_eq!(taken.iter().map(|(k, _)| k.as_str()).collect::<Vec<_>>(), ["a/s2"]);
    assert!(rows.is_empty());
    assert!(rows.by_peer.is_empty(), "no empty entry is left behind");
    assert!(rows.names.is_empty(), "no name entry is left behind");
}

#[test]
fn a_row_replaced_in_place_keeps_its_index_and_a_rename_moves_it() {
    let mut rows = RemoteRows::default();
    let named = |name: &str, status: &str| {
        let (key, mut r) = row("a", "s1", status);
        r.summary = json!({"sessionId": "s1", "peer": "a", "status": status, "name": name}).into();
        (key, r)
    };
    let (key, r) = named("a/one", "running");
    rows.insert(key.clone(), r);
    let writes = rows.writes;
    let (_, r) = named("a/one", "ready");
    rows.insert(key.clone(), r);
    assert_eq!(rows.writes, writes + 2, "a replace counts as the take and insert it was");
    assert_eq!(rows.find_mux("a", "s1").unwrap().1.summary.status(), Some("ready"));
    assert_eq!(rows.names.by_name.get("a/one").map(|k| k.len()), Some(1));

    let (_, r) = named("a/two", "ready");
    rows.insert(key.clone(), r);
    assert!(rows.names.by_name.get("a/one").is_none(), "the old name is dropped");
    assert_eq!(rows.names.by_name.get("a/two").map(|k| k.len()), Some(1));
    rows.take(&key);
    assert!(rows.names.is_empty() && rows.by_peer.is_empty());
}

#[test]
fn marking_one_peer_stale_leaves_the_others_rows() {
    let mut rows = RemoteRows::default();
    for (peer, mux) in [("a", "s1"), ("b", "s1")] {
        let (key, r) = row(peer, mux, "running");
        rows.insert(key, r);
    }
    assert_eq!(rows.mark_peer_stale("a", None).len(), 1);
    assert_eq!(rows.find_mux("b", "s1").unwrap().1.summary.status(), Some("running"));
}

/// One step of the model check below.
#[derive(Debug, Clone)]
enum Op {
    /// A row of peer `.0`'s session `.1`, with status `.2` and, maybe, pair tags `.3`.
    Insert(u8, u8, u8, Option<(u8, u8)>),
    Take(u8, u8),
    TakePeer(u8),
    MarkStale(u8, Option<u8>),
    /// Keep a clone of the table as it is now: it must never change after.
    Snapshot,
}

const PEERS: u8 = 4;
const MUXES: u8 = 6;
const PAIRS: u8 = 3;
const STATUSES: [&str; 4] = ["running", "idle", "closed", "unreachable"];

fn op() -> impl proptest::strategy::Strategy<Value = Op> {
    use proptest::prelude::*;
    let pair = proptest::option::of((0..PAIRS, 0..PAIRS));
    prop_oneof![
        6 => (0..PEERS, 0..MUXES, 0..STATUSES.len() as u8, pair)
            .prop_map(|(p, m, s, t)| Op::Insert(p, m, s, t)),
        3 => (0..PEERS, 0..MUXES).prop_map(|(p, m)| Op::Take(p, m)),
        1 => (0..PEERS).prop_map(Op::TakePeer),
        2 => (0..PEERS, proptest::option::of(0..3u8)).prop_map(|(p, s)| Op::MarkStale(p, s)),
        1 => Just(Op::Snapshot),
    ]
}

fn peer_of(p: u8) -> String {
    format!("peer-{p}")
}

fn pair_of_ix((parent, handle): (u8, u8)) -> (String, String) {
    (format!("parent-{parent}"), format!("h{handle}"))
}

type Model = std::collections::HashMap<String, RemoteSession>;

/// The model's answer to every index the table keeps, read the slow way: a walk of every row.
fn agrees(rows: &RemoteRows, model: &Model) -> Result<(), String> {
    let fail = |what: String| Err(what);
    if rows.len() != model.len() {
        return fail(format!("len {} != model {}", rows.len(), model.len()));
    }
    for (key, row) in model {
        let Some(got) = rows.get(key) else { return fail(format!("missing {key}")) };
        if got.summary != row.summary || got.peer != row.peer {
            return fail(format!("row {key} differs"));
        }
    }
    let mut counts: HashMap<String, usize> = HashMap::new();
    for row in model.values() {
        *counts.entry(row.peer.clone()).or_default() += 1;
    }
    if rows.peer_counts() != counts {
        return fail(format!("peer_counts {:?} != model {counts:?}", rows.peer_counts()));
    }
    // The list order, closed rows too and live ones only, from the top: a sort of every row.
    let place = |r: &RemoteSession| {
        (
            std::cmp::Reverse(r.summary.updated_ms()),
            r.summary.session_id().unwrap_or("").to_owned(),
            r.summary.peer().map(str::to_owned),
            r.receipt.qualified_id(),
        )
    };
    for open_only in [false, true] {
        let mut want: Vec<_> =
            model.values().filter(|r| !open_only || !r.summary.closed()).map(place).collect();
        want.sort();
        let got: Vec<_> = rows.in_order(None, open_only).map(|r| place(r)).collect();
        if got != want {
            return fail(format!("in_order(open_only {open_only}) {got:?} != {want:?}"));
        }
    }
    let closed = model.values().filter(|r| r.summary.closed()).count();
    if rows.closed_count() != closed {
        return fail(format!("closed_count {} != model {closed}", rows.closed_count()));
    }
    for p in 0..PEERS {
        let peer = peer_of(p);
        let mut want: Vec<&String> =
            model.iter().filter(|(_, r)| r.peer == peer).map(|(k, _)| k).collect();
        want.sort();
        let mut got: Vec<&String> = rows.of_peer(&peer).map(|(k, _)| k).collect();
        got.sort();
        if got != want {
            return fail(format!("of_peer({peer}) {got:?} != model {want:?}"));
        }
        if rows.has_peer(&peer) == want.is_empty() {
            return fail(format!("has_peer({peer})"));
        }
        // The closed-row bound's reads, the slow way: a sort of the peer's closed rows.
        let mut closed: Vec<(u64, String)> = model
            .iter()
            .filter(|(_, r)| r.peer == peer && r.summary.closed())
            .map(|(k, r)| (r.summary.updated_ms(), k.clone()))
            .collect();
        closed.sort();
        if rows.closed_of_peer(&peer) != closed.len() {
            return fail(format!("closed_of_peer({peer}) != {}", closed.len()));
        }
        for kept in [0, 1, 3] {
            let want: Vec<String> = closed
                .iter()
                .take(closed.len().saturating_sub(kept))
                .map(|(_, k)| k.clone())
                .collect();
            if rows.closed_of_peer_past(&peer, kept) != want {
                return fail(format!("closed_of_peer_past({peer}, {kept}) != {want:?}"));
            }
        }
        for m in 0..MUXES {
            let mux = format!("s{m}");
            let want = model
                .iter()
                .find(|(_, r)| r.peer == peer && r.receipt.mux_session_id == mux)
                .map(|(k, _)| k.clone());
            let got = rows.find_mux(&peer, &mux).map(|(k, _)| k.clone());
            if got != want {
                return fail(format!("find_mux({peer}, {mux}) {got:?} != model {want:?}"));
            }
        }
    }
    for parent in 0..PAIRS {
        for handle in 0..PAIRS {
            let pair = pair_of_ix((parent, handle));
            let mut want: Vec<String> = model
                .values()
                .filter(|r| r.summary.pair().as_ref() == Some(&pair))
                .map(|r| r.receipt.qualified_id())
                .collect();
            want.sort();
            let mut got: Vec<String> =
                rows.with_pair(&pair).map(|r| r.receipt.qualified_id()).collect();
            got.sort();
            if got != want {
                return fail(format!("with_pair({pair:?}) {got:?} != model {want:?}"));
            }
        }
    }
    let pairs =
        model.values().filter_map(|r| r.summary.pair()).collect::<std::collections::HashSet<_>>();
    if rows.pairs() != pairs.len() {
        return fail(format!("pairs {} != model {}", rows.pairs(), pairs.len()));
    }
    Ok(())
}

/// Applies `op` to the table and the model alike.
fn apply(rows: &mut RemoteRows, model: &mut Model, op: &Op) -> Result<(), String> {
    match *op {
        Op::Insert(p, m, s, pair) => {
            let (key, mut r) = row(&peer_of(p), &format!("s{m}"), STATUSES[s as usize]);
            let mut summary = r.summary.value();
            // A few times, with ties: the list order moves with each write.
            summary["updatedAt"] = json!((u64::from(m) * 7 + u64::from(s)) % 5);
            if let Some(pair) = pair {
                let (parent, handle) = pair_of_ix(pair);
                summary["tags"] = json!({"mux.parent": parent, "mux.handle": handle});
            }
            r.summary = summary.into();
            model.insert(key.clone(), r.clone());
            rows.insert(key, r);
        }
        Op::Take(p, m) => {
            let key = format!("{}/s{m}", peer_of(p));
            let got = rows.take(&key).map(|r| r.summary.clone());
            let want = model.remove(&key).map(|r| r.summary);
            if got != want {
                return Err(format!("take({key}) {got:?} != model {want:?}"));
            }
        }
        Op::TakePeer(p) => {
            let peer = peer_of(p);
            let mut got: Vec<String> = rows.take_peer(&peer).into_iter().map(|(k, _)| k).collect();
            let mut want: Vec<String> =
                model.iter().filter(|(_, r)| r.peer == peer).map(|(k, _)| k.clone()).collect();
            model.retain(|_, r| r.peer != peer);
            got.sort();
            want.sort();
            if got != want {
                return Err(format!("take_peer({peer}) {got:?} != model {want:?}"));
            }
        }
        Op::MarkStale(p, seen) => {
            let peer = peer_of(p);
            let seen = seen.map(u64::from);
            // Half the peers are marked as a peer's outage marks them: built from a snapshot,
            // put in under the lock.
            let changed = if p % 2 == 0 {
                let snapshot = rows.clone();
                let marks = snapshot.stale_marks(&peer, seen);
                rows.put_stale_marks_built_from(marks)
                    .ok_or_else(|| "marks built from a current snapshot were refused".to_owned())?
            } else {
                rows.mark_peer_stale(&peer, seen)
            };
            let mut got: Vec<Value> = changed.iter().map(PeerRow::value).collect();
            let mut want: Vec<Value> = Vec::new();
            for r in model.values_mut().filter(|r| r.peer == peer) {
                let mut summary = r.summary.value();
                if super::super::peer_cache::mark_stale(&mut summary, seen) {
                    want.push(summary.clone());
                    r.summary = summary.into();
                }
            }
            let by_id = |v: &Value| v["sessionId"].as_str().unwrap_or_default().to_owned();
            got.sort_by_key(by_id);
            want.sort_by_key(by_id);
            if got != want {
                return Err(format!("mark_peer_stale({peer}) {got:?} != model {want:?}"));
            }
        }
        Op::Snapshot => {}
    }
    Ok(())
}

proptest::proptest! {
    #![proptest_config(proptest::prelude::ProptestConfig { cases: 256, ..Default::default() })]

    /// Every index (`of_peer`, `find_mux`, `peer_counts`, `with_pair`) answers what a walk
    /// of a plain map of the same rows answers, after every write; and a clone taken at any
    /// point (a published snapshot) keeps answering what the table held then, whatever is
    /// written after: the persistent maps share nodes, never changes.
    #[test]
    fn the_indexes_agree_with_a_plain_map_and_clones_never_move(
        ops in proptest::collection::vec(op(), 1..120),
    ) {
        let (mut rows, mut model) = (RemoteRows::default(), Model::new());
        let mut kept: Vec<(RemoteRows, Model)> = Vec::new();
        for op in &ops {
            if let Op::Snapshot = op {
                kept.push((rows.clone(), model.clone()));
            }
            apply(&mut rows, &mut model, op).map_err(proptest::test_runner::TestCaseError::fail)?;
            agrees(&rows, &model)
                .map_err(|e| proptest::test_runner::TestCaseError::fail(format!("after {op:?}: {e}")))?;
        }
        for (n, (snapshot, then)) in kept.iter().enumerate() {
            agrees(snapshot, then)
                .map_err(|e| proptest::test_runner::TestCaseError::fail(format!("snapshot {n}: {e}")))?;
        }
    }
}

/// A row as a peer lists it: `name` already carries `PEER/` (`Hub::remote_summary`).
fn named_row(peer: &str, mux: &str, name: &str) -> (String, RemoteSession) {
    let receipt = SessionReceipt::new(peer, mux, None, 0);
    let summary = json!({"sessionId": mux, "peer": peer, "status": "running", "name": name});
    (receipt.qualified_id(), RemoteSession { peer: peer.into(), summary: summary.into(), receipt })
}

/// Every key, through the indexes, finds exactly the rows a walk over all of them finds,
/// through every write.
#[test]
fn the_indexes_find_what_a_walk_finds() {
    use super::super::peers::{names_remote, remote_segment};
    let mut rows = RemoteRows::default();
    let rows_of = [
        ("a", "0a1b-1", "a/lane"),
        ("a", "0a1b-2", "a/coord/lane"),
        ("b", "0a1c-1", "b/coord/lane"),
        ("b", "0a1c-2", "b/0a1b-1"),
        ("c", "x", "c"),
        ("c", "y", "c/"),
        ("c", "z", "other/name"),
    ];
    for (peer, mux, name) in rows_of {
        let (key, r) = named_row(peer, mux, name);
        rows.insert(key, r);
    }
    let keys = [
        "",
        "a",
        "a/",
        "a/0",
        "a/0a1b-1",
        "0a1b-1",
        "0a1",
        "0a1b",
        "lane",
        "coord/lane",
        "a/lane",
        "a/coord/lane",
        "b/lane",
        "b/coord/lane",
        "coord",
        "b/0a1b-1",
        "c",
        "c/",
        "c/x",
        "x",
        "name",
        "other/name",
        "c/name",
        "c/other/name",
        "missing",
        "/lane",
    ];
    let check = |rows: &RemoteRows| {
        for key in keys {
            let mut walked: Vec<&String> =
                rows.iter().filter(|(id, r)| names_remote(id, r, key)).map(|(k, _)| k).collect();
            let mut found: Vec<&String> = rows
                .named(key)
                .into_iter()
                .filter(|(id, r)| names_remote(id, r, key))
                .map(|(k, _)| k)
                .collect();
            walked.sort();
            found.sort();
            assert_eq!(found, walked, "names {key:?}");
            let mut walked: Vec<&String> =
                rows.iter().filter(|(_, r)| remote_segment(r, key)).map(|(k, _)| k).collect();
            let mut found: Vec<&String> = rows
                .short_named(key)
                .into_iter()
                .filter(|(_, r)| remote_segment(r, key))
                .map(|(k, _)| k)
                .collect();
            walked.sort();
            found.sort();
            assert_eq!(found, walked, "short name {key:?}");
        }
    };
    check(&rows);
    // A renamed row is found by its new name only.
    let (key, r) = named_row("a", "0a1b-1", "a/renamed/lane");
    rows.insert(key, r);
    check(&rows);
    rows.take("b/0a1c-1");
    check(&rows);
    rows.take_peer("c");
    check(&rows);
    rows.take_peer("a");
    rows.take_peer("b");
    assert!(rows.names.is_empty(), "no name entry is left behind");
}

/// The cost guard: a bare session id, the key an app chat page sends for a peer's chat,
/// reads the one row it names out of 12,000 (30 peers of 400), not all of them.
#[test]
fn a_bare_id_reads_only_its_own_row_at_12000_rows() {
    let mut rows = RemoteRows::default();
    for p in 0..30 {
        for s in 0..400 {
            let peer = format!("peer-{p}");
            let (key, r) = named_row(
                &peer,
                &format!("01a1c7f2-{p:04}-{s:04}"),
                &format!("{peer}/coord/lane-{s}"),
            );
            rows.insert(key, r);
        }
    }
    assert_eq!(rows.len(), 12_000);
    assert_eq!(rows.named("01a1c7f2-0007-0123").len(), 1);
    assert_eq!(rows.named("01a1c7f2-0007-9999").len(), 0, "a miss reads no row");
    assert_eq!(rows.named("peer-7/coord/lane-5").len(), 1);
    assert_eq!(rows.short_named("lane-5").len(), 30, "one per peer with that short name");
    assert_eq!(rows.short_named("missing").len(), 0);
}

/// `exact_of_peer` finds every row of the peer a walk finds naming the key exactly, by its
/// name, alias (stored or spoken), handle (set or default) in any case, a former name or an
/// id prefix, through a rename and a removal.
#[test]
fn the_exact_index_finds_every_row_a_walk_names_exactly() {
    use crate::session_handle::{matches, spoken_alias};
    let mut rows = RemoteRows::default();
    let row = |peer: &str, mux: &str, extra: Value| {
        let receipt = SessionReceipt::new(peer, mux, None, 0);
        let mut summary = json!({"sessionId": mux, "peer": peer, "status": "running"});
        for (k, v) in extra.as_object().into_iter().flatten() {
            summary[k] = v.clone();
        }
        (
            receipt.qualified_id(),
            RemoteSession { peer: peer.into(), summary: summary.into(), receipt },
        )
    };
    let all = [
        ("a", "0a1b-1", json!({"name": "a/lane"})),
        ("a", "0a1b-2", json!({"name": "lane", "handle": "Fig-Lane"})),
        ("a", "4f0e2c1a-0000-4000-8a2b-0123456789ab", json!({"name": "a/x"})),
        ("a", "0a1b-3", json!({"name": "a/y", "tags": {"session.alias": "big+lane"}})),
        ("a", "0a1b-4", json!({"name": "a/z", "formerNames": ["lane"]})),
        ("b", "0a1c-1", json!({"name": "b/lane", "tags": {"session.alias": "lane"}})),
    ];
    for (peer, mux, extra) in all.clone() {
        let (key, r) = row(peer, mux, extra);
        rows.insert(key, r);
    }
    let mut keys: Vec<String> =
        ["lane", "fig-lane", "FIG-LANE", "big lane", "big+lane", "0a1b", "0a1b-4", "x", "missing"]
            .map(String::from)
            .to_vec();
    keys.push(
        crate::session_handle::default_handle("4f0e2c1a-0000-4000-8a2b-0123456789ab")
            .to_uppercase(),
    );
    let check = |rows: &RemoteRows| {
        for peer in ["a", "b", "c"] {
            for key in &keys {
                let exact = |r: &RemoteSession| {
                    let name = r.summary.name().unwrap_or_default();
                    let bare = name.strip_prefix(&format!("{peer}/")).unwrap_or(name);
                    let alias = r.summary.alias();
                    bare == key
                        || alias == Some(key.as_str())
                        || alias.map(spoken_alias).as_deref() == Some(key.as_str())
                        || r.receipt.mux_session_id.starts_with(key.as_str())
                        || matches(r.summary.handle(), &r.receipt.mux_session_id, key)
                        || r.summary.has_former_name(key)
                };
                let mut walked: Vec<&String> =
                    rows.of_peer(peer).filter(|(_, r)| exact(r)).map(|(k, _)| k).collect();
                let mut found: Vec<&String> = rows
                    .exact_of_peer(peer, key)
                    .into_iter()
                    .filter(|(_, r)| exact(r))
                    .map(|(k, _)| k)
                    .collect();
                walked.sort();
                found.sort();
                assert_eq!(found, walked, "{peer}/{key}");
            }
        }
    };
    check(&rows);
    let (key, r) = row("a", "0a1b-2", json!({"name": "renamed", "handle": "Fig-Other"}));
    rows.insert(key, r);
    check(&rows);
    assert!(rows.exact_of_peer("a", "fig-lane").is_empty(), "a changed handle leaves its old one");
    rows.take_peer("a");
    rows.take_peer("b");
    assert!(rows.names.is_empty(), "no name entry is left behind");
}

/// Deterministic fleet-scale benchmark simulating `RemoteTable::write()` holds (12,000 rows across
/// 30 peers, live published snapshot cloned for CoW sharing) under streaming `updatedAt` updates
/// (256-row holds, matching `CHANGES_PER_HOLD`) and 1,000-row single-peer refresh.
#[test]
fn bench_remote_rows_streaming_updates_at_12000_rows() {
    const PEERS: usize = 30;
    const PER_PEER: usize = 400;
    const BATCH: usize = 256;
    const ROUNDS: usize = 10;

    let make_row = |p: usize, s: usize, updated: u64, status: &str| {
        let peer = format!("peer-{p}");
        let mux = format!("01a1c7f2-{p:04}-{s:04}");
        let receipt = SessionReceipt::new(&peer, &mux, None, 0);
        let summary = json!({
            "sessionId": mux,
            "peer": peer,
            "name": format!("{peer}/coord/lane-{s}"),
            "handle": format!("lane-{s}"),
            "status": status,
            "updatedAt": updated,
            "formerNames": [format!("old-{p}-{s}")],
            "tags": {
                "session.alias": format!("alias-{p}-{s}"),
                "mux.parent": format!("parent-{p}"),
                "mux.handle": format!("h-{s}"),
            },
        });
        (receipt.qualified_id(), Arc::new(RemoteSession { peer, summary: summary.into(), receipt }))
    };

    let mut base = RemoteRows::default();
    for p in 0..PEERS {
        for s in 0..PER_PEER {
            let (key, r) = make_row(p, s, 1_000 + s as u64, "running");
            base.insert_shared(key, r);
        }
    }
    assert_eq!(base.len(), PEERS * PER_PEER);

    // Pre-build 10 rounds of 256 streaming updates (bumped updatedAt, toggled status), so timing
    // isolates `RemoteRows::insert_shared` under a live published CoW snapshot.
    let rounds: Vec<Vec<(String, Arc<RemoteSession>)>> = (0..ROUNDS)
        .map(|round| {
            let status = if round % 2 == 0 { "idle" } else { "running" };
            (0..BATCH)
                .map(|i| {
                    let p = (round * 7 + i) % PEERS;
                    let s = (round * 31 + i) % PER_PEER;
                    make_row(p, s, 10_000 + (round * BATCH + i) as u64, status)
                })
                .collect()
        })
        .collect();

    let route_before = base.route_changes;
    let mut published = base;
    let mut hold_us = Vec::with_capacity(ROUNDS);
    for batch in rounds {
        let start = std::time::Instant::now();
        let mut copy = published.clone();
        for (key, row) in batch {
            copy.insert_shared(key, row);
        }
        published = copy;
        hold_us.push(start.elapsed().as_micros());
    }
    let route_delta = published.route_changes - route_before;
    let mut sorted = hold_us.clone();
    sorted.sort_unstable();
    let p50 = sorted[sorted.len() / 2];
    let p95 = sorted[(sorted.len() * 95 / 100).min(sorted.len() - 1)];
    let max = *sorted.last().unwrap();
    let total: u128 = sorted.iter().sum();
    let us_per_row = total as f64 / (ROUNDS * BATCH) as f64;
    eprintln!(
        "BENCH remote_rows_streaming rows=12000 batch={BATCH} rounds={ROUNDS} p50_ms={:.3} p95_ms={:.3} max_ms={:.3} us_per_row={:.2} route_changes_delta={route_delta}",
        p50 as f64 / 1_000.0,
        p95 as f64 / 1_000.0,
        max as f64 / 1_000.0,
        us_per_row,
    );

    // Single-peer refresh: 400 rows of peer-0 all bumping updatedAt under one writer hold.
    let refresh: Vec<(String, Arc<RemoteSession>)> =
        (0..PER_PEER).map(|s| make_row(0, s, 90_000 + s as u64, "running")).collect();
    let start = std::time::Instant::now();
    let mut copy = published.clone();
    for (key, row) in refresh {
        copy.insert_shared(key, row);
    }
    let refresh_us = start.elapsed().as_micros();
    published = copy;
    eprintln!(
        "BENCH remote_rows_peer_refresh rows=12000 updated={PER_PEER} hold_ms={:.3} us_per_row={:.2}",
        refresh_us as f64 / 1_000.0,
        refresh_us as f64 / PER_PEER as f64,
    );
    assert_eq!(published.len(), PEERS * PER_PEER);
}

#[test]
fn updated_at_and_closed_transitions_preserve_every_index_without_spurious_route_changes() {
    let make = |mux: &str, status: &str, updated: u64, name: &str| {
        let receipt = SessionReceipt::new("a", mux, None, 0);
        let summary = json!({
            "sessionId": mux,
            "peer": "a",
            "status": status,
            "updatedAt": updated,
            "name": name,
            "handle": "fig-lane",
            "formerNames": ["legacy-lane"],
            "tags": {
                "session.alias": "big+lane",
                "mux.parent": "p1",
                "mux.handle": "h1",
            },
        });
        (
            receipt.qualified_id(),
            Arc::new(RemoteSession { peer: "a".into(), summary: summary.into(), receipt }),
        )
    };

    let mut rows = RemoteRows::default();
    let (k1, r1) = make("s1", "running", 100, "a/one");
    let (k2, r2) = make("s2", "running", 150, "a/two");
    rows.insert_shared(k1.clone(), r1);
    rows.insert_shared(k2.clone(), r2);

    // 1. Open -> open with bumped updatedAt: reorders open_order, leaves route_changes untouched.
    let route_before = rows.route_changes;
    let writes_before = rows.writes;
    let (_, r1_next) = make("s1", "idle", 200, "a/one");
    rows.insert_shared(k1.clone(), r1_next);
    assert_eq!(rows.route_changes, route_before, "updatedAt bump alone does not change routes");
    assert_eq!(rows.writes, writes_before + 2);
    let ordered: Vec<&str> =
        rows.in_order(None, true).filter_map(|r| r.summary.session_id()).collect();
    assert_eq!(ordered, ["s1", "s2"]);
    assert_eq!(rows.named("a/one").len(), 1);
    assert_eq!(rows.exact_of_peer("a", "big lane").len(), 2);
    assert_eq!(rows.with_pair(&("p1".into(), "h1".into())).count(), 2);

    // 2. Open -> closed: bumps route_changes once, moves from open_order to closed_order/closed_by_peer.
    let (_, r1_closed) = make("s1", "closed", 300, "a/one");
    rows.insert_shared(k1.clone(), r1_closed);
    assert_eq!(rows.route_changes, route_before + 1);
    assert_eq!(rows.closed_count(), 1);
    assert_eq!(rows.closed_of_peer("a"), 1);
    let open: Vec<&str> =
        rows.in_order(None, true).filter_map(|r| r.summary.session_id()).collect();
    assert_eq!(open, ["s2"]);
    let all: Vec<&str> =
        rows.in_order(None, false).filter_map(|r| r.summary.session_id()).collect();
    assert_eq!(all, ["s1", "s2"]);

    // 3. Closed -> closed with bumped updatedAt: updates closed_order & closed_by_peer, no route_change.
    let route_closed = rows.route_changes;
    let (_, r1_closed2) = make("s1", "closed", 400, "a/one");
    rows.insert_shared(k1.clone(), r1_closed2);
    assert_eq!(rows.route_changes, route_closed);
    assert_eq!(rows.closed_count(), 1);
    assert_eq!(rows.closed_of_peer("a"), 1);
    assert_eq!(rows.closed_of_peer_past("a", 0), vec![k1.clone()]);

    // 4. Closed -> open: bumps route_changes, removes empty closed_by_peer bucket, restores open_order.
    let (_, r1_reopen) = make("s1", "running", 500, "a/one");
    rows.insert_shared(k1.clone(), r1_reopen);
    assert_eq!(rows.route_changes, route_closed + 1);
    assert_eq!(rows.closed_count(), 0);
    assert_eq!(rows.closed_of_peer("a"), 0);
    assert!(rows.closed_by_peer.is_empty());
    let open: Vec<&str> =
        rows.in_order(None, true).filter_map(|r| r.summary.session_id()).collect();
    assert_eq!(open, ["s1", "s2"]);

    // 5. Rename still falls through to full re-index and drops old name.
    let (_, r1_renamed) = make("s1", "running", 600, "a/renamed");
    rows.insert_shared(k1.clone(), r1_renamed);
    assert!(rows.named("a/one").is_empty());
    assert_eq!(rows.named("a/renamed").len(), 1);

    // Clean removal leaves zero leaked entries in any index.
    rows.take_peer("a");
    assert!(rows.is_empty());
    assert!(rows.open_order.is_empty());
    assert!(rows.closed_order.is_empty());
    assert!(rows.closed_by_peer.is_empty());
    assert!(rows.names.is_empty());
}
