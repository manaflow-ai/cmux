use super::*;

fn apply(target: &mut Value, patch: &Value) {
    assert!(super::apply(target, patch), "{patch} applies to {target}");
}

fn roundtrip(old: Value, new: Value) -> Value {
    let mut rows = SentRows::default();
    assert!(matches!(rows.change("s", true, &old), Change::Whole { row_seq: 1 }));
    let Change::Patch { patch, row_seq } = rows.change("s", true, &new) else {
        panic!("a second row of the same kind is a patch")
    };
    assert_eq!(row_seq, 2);
    let mut held = old;
    apply(&mut held, &patch);
    assert_eq!(strip_nulls(held), strip_nulls(new), "patch {patch}");
    patch
}

/// Absent and null are the same row.
fn strip_nulls(v: Value) -> Value {
    match v {
        Value::Object(o) => Value::Object(
            o.into_iter().filter(|(_, v)| !v.is_null()).map(|(k, v)| (k, strip_nulls(v))).collect(),
        ),
        Value::Array(a) => Value::Array(a.into_iter().map(strip_nulls).collect()),
        v => v,
    }
}

fn spans(range: std::ops::Range<u64>, open_end: u64) -> Vec<Value> {
    range
        .map(|i| json!({"turnSeq": i, "turnId": format!("t{i}"), "category": "model", "startAt": i * 10, "endAt": if i == open_end { i * 10 + 7 } else { i * 10 + 5 }}))
        .collect()
}

#[test]
fn a_patch_takes_the_held_row_to_the_new_one() {
    roundtrip(json!({"a": 1, "b": {"c": "x", "d": [1, 2]}}), json!({"a": 2, "b": {"c": "x"}}));
    roundtrip(json!({"a": null}), json!({"a": {"b": null, "c": 1}}));
    roundtrip(json!({"a": [1, 2, 3]}), json!({"a": "now a string"}));
    roundtrip(json!({"a": "x"}), json!({"a": ["x", {"y": null}]}));
    roundtrip(json!({"a": [1, 2, 3, 4, 5]}), json!({"a": [5, 4, 3]}));
    roundtrip(json!({"a": 1}), json!({}));
    let same = roundtrip(json!({"a": 1, "b": null}), json!({"a": 1}));
    assert_eq!(same, json!({}));
}

/// The breakdown's spans as a running turn moves them: the open span's end moves, and a full
/// window drops its oldest when a new one starts. Only the moved items go out.
#[test]
fn spans_go_out_as_a_splice() {
    let old = json!({"timeBreakdown": {"totalMs": 1, "spans": spans(0..512, 511)}});
    let mut grown = spans(0..512, 999);
    grown[511]["endAt"] = json!(511 * 10 + 9);
    let new = json!({"timeBreakdown": {"totalMs": 2, "spans": grown}});
    let patch = roundtrip(old.clone(), new);
    assert_eq!(patch["timeBreakdown"]["spans"]["$splice"][1], 511, "{patch}");
    assert!(patch.to_string().len() < 300, "{patch}");

    let slid = json!({"timeBreakdown": {"totalMs": 2, "spans": spans(1..513, 512)}});
    let patch = roundtrip(old, slid);
    assert_eq!(patch["timeBreakdown"]["spans"]["$splice"][0], 1, "{patch}");
    assert!(patch.to_string().len() < 400, "{patch}");
}

/// A change row that does not owe the chart leaves it out: the patch keeps it (no `null`),
/// and the next turn's chart splices onto the held one instead of going out whole.
#[test]
fn a_left_out_breakdown_stays_held_and_the_next_one_splices() {
    let mut rows = SentRows::default();
    let first = json!({"title": "a", "timeBreakdown": {"totalMs": 1, "spans": spans(0..512, 511)}});
    assert!(matches!(rows.change("s", true, &first), Change::Whole { .. }));
    let mut held = first.clone();
    let Change::Patch { patch, .. } = rows.change("s", true, &json!({"title": "b"})) else {
        panic!("a patch")
    };
    assert_eq!(patch, json!({"title": "b"}), "no null for the left-out chart");
    apply(&mut held, &patch);
    assert_eq!(held["timeBreakdown"], first["timeBreakdown"]);
    let next = json!({"title": "b", "timeBreakdown": {"totalMs": 2, "spans": spans(1..513, 512)}});
    let Change::Patch { patch, .. } = rows.change("s", true, &next) else { panic!("a patch") };
    assert_eq!(patch["timeBreakdown"]["spans"]["$splice"][0], 1, "{patch}");
    assert!(patch.to_string().len() < 400, "{patch}");
    apply(&mut held, &patch);
    assert_eq!(held, next);
}

#[test]
fn a_new_kind_of_row_or_a_forgotten_one_goes_out_whole() {
    let mut rows = SentRows::default();
    assert!(matches!(rows.change("s", false, &json!({"a": 1})), Change::Whole { row_seq: 1 }));
    assert!(matches!(rows.change("s", true, &json!({"a": 1})), Change::Whole { row_seq: 2 }));
    assert!(matches!(rows.change("s", true, &json!({"a": 2})), Change::Patch { row_seq: 3, .. }));
    // A resync: whole, numbered on; patches after it.
    rows.resend("s");
    assert!(matches!(rows.change("s", true, &json!({"a": 2})), Change::Whole { row_seq: 4 }));
    assert!(matches!(rows.change("s", true, &json!({"a": 3})), Change::Patch { row_seq: 5, .. }));
    rows.forget("s");
    assert!(matches!(rows.change("s", true, &json!({"a": 2})), Change::Whole { row_seq: 1 }));
    for i in 0..MAX_ROWS + 10 {
        rows.change(&format!("c{i}"), true, &json!({}));
    }
    assert!(rows.rows.len() <= MAX_ROWS);
}
/// A client asks with `true` (version 1) or a version; a daemon before version 2 took only
/// `true`, so a link's `2` reads there as not asking.
#[test]
fn a_client_asks_with_true_or_a_version() {
    assert!(allowed(&json!({"_meta": {"acpmux": {"sessionChangedDelta": true}}})));
    assert!(allowed(&json!({"_meta": {"acpmux": {"sessionChangedDelta": VERSION}}})));
    assert!(!allowed(&json!({"_meta": {"acpmux": {"sessionChangedDelta": false}}})));
    assert!(!allowed(&json!({"_meta": {"acpmux": {"sessionChangedDelta": 0}}})));
    assert!(!allowed(&json!({})));
}

/// A splice that does not fit the held array is refused, not a panic: the client reads the
/// row whole instead.
#[test]
fn a_patch_that_does_not_fit_is_refused() {
    let mut held = json!({"a": [1, 2]});
    assert!(!super::apply(&mut held, &json!({"a": {"$splice": [1, 5, []]}})));
    let mut held = json!({"a": 1});
    assert!(!super::apply(&mut held, &json!({"a": {"$splice": [0, 0, []]}})));
    let mut held = json!({"a": [1]});
    assert!(!super::apply(&mut held, &json!({"a": {"$splice": ["x", 0, []]}})));
}

/// A peer reads rows masked: the patches between two masked rows take the masked old row to
/// the masked new one, and never carry the secret the raw row has.
#[test]
fn a_masked_rows_patch_takes_the_masked_row_on_and_carries_no_secret() {
    let token = format!("gh{}_{}", "p", "aZ3kQ9mX7pL2vB8nR4tW6yC1dF5gH0jS1234");
    let row = |title: &str, prompt: &str| {
        json!({"sessionId": "s", "harness": "claude", "lastSeq": 1, "title": title,
               "lastPrompt": prompt, "status": "running"})
    };
    let old = row("plain", "hello");
    let new = row(&format!("fix {token}"), &format!("use {token} now"));
    let masked = |v: &Value| crate::server::peer_text::masked_row(v).unwrap_or(v.clone());
    let mut rows = SentRows::default();
    assert!(matches!(rows.change("s", true, &masked(&old)), Change::Whole { row_seq: 1 }));
    let Change::Patch { patch, .. } = rows.change("s", true, &masked(&new)) else {
        panic!("a patch")
    };
    assert!(!patch.to_string().contains(&token), "{patch}");
    let mut held = masked(&old);
    apply(&mut held, &patch);
    assert_eq!(held, masked(&new));
    assert_ne!(held["title"], new["title"], "the title is masked");
}

/// A watcher of more busy chats than a peer's link holds settles on patches: after each
/// chat's first row, every change of 370 chats changing in turn is a patch (an idle app,
/// 2026-11-27: 370 chats changed within two minutes, and the bound of 256 sent most
/// changes whole forever). A peer's link keeps its bound, the one its side holds.
#[test]
fn a_local_watcher_of_many_busy_chats_hears_patches_after_the_first_row() {
    let chats = 370;
    let mut local = SentRows::bounded(bound(true));
    let mut link = SentRows::bounded(bound(false));
    let (mut local_whole, mut link_whole) = (0, 0);
    for round in 0..5u64 {
        for i in 0..chats {
            let row = json!({"sessionId": format!("c{i}"), "eventCount": round, "preview": "x".repeat(200)});
            if matches!(local.change(&format!("c{i}"), false, &row), Change::Whole { .. }) {
                local_whole += 1;
            }
            if matches!(link.change(&format!("c{i}"), false, &row), Change::Whole { .. }) {
                link_whole += 1;
            }
        }
    }
    assert_eq!(local_whole, chats, "only each chat's first row goes whole");
    assert!(local.rows.len() == chats);
    assert!(link.rows.len() <= MAX_ROWS);
    assert!(link_whole > chats, "past its bound a link hears rows whole again");
}

/// Past the bound the row sent longest ago goes, never one just sent.
#[test]
fn the_row_sent_longest_ago_goes_first() {
    let mut rows = SentRows::bounded(3);
    for id in ["a", "b", "c"] {
        rows.change(id, false, &json!({"n": 0}));
    }
    // `a` changes again: `b` is now the one sent longest ago.
    assert!(matches!(rows.change("a", false, &json!({"n": 1})), Change::Patch { .. }));
    rows.change("d", false, &json!({"n": 0}));
    assert!(rows.rows.contains_key("a") && !rows.rows.contains_key("b"));
    assert!(matches!(rows.change("a", false, &json!({"n": 2})), Change::Patch { .. }));
    assert!(matches!(rows.change("b", false, &json!({"n": 1})), Change::Whole { row_seq: 1 }));
}

/// A change hashes each value of the new row once, the shape the connection keeps: the diff
/// compares that shape with the held one, never hashing the row again (it hashed every row twice,
/// about half of `send_row` with 25 chats streaming).
#[test]
fn a_change_hashes_the_new_row_once() {
    let row = |n: u64| json!({"status": "running", "seq": n, "title": "t", "timeBreakdown": {"totalMs": n, "spans": spans(0..64, 63)}, "tools": [{"name": "a"}, {"name": "b"}]});
    let mut rows = SentRows::default();
    let before = hashed();
    rows.change("s", true, &row(1));
    let whole = hashed() - before;
    let before = hashed();
    let Change::Patch { patch, .. } = rows.change("s", true, &row(2)) else {
        panic!("a second row of the same kind is a patch")
    };
    assert_eq!(hashed() - before, whole, "a patch hashes what the whole row did, once");
    assert_eq!(patch["seq"], json!(2), "{patch}");
    assert_eq!(patch["timeBreakdown"]["totalMs"], json!(2), "{patch}");
    assert!(patch.get("tools").is_none() && patch.get("status").is_none(), "{patch}");
}

/// A number is hashed by its value: equal numbers are the same row, different ones are not,
/// whatever their form.
#[test]
fn numbers_hash_by_their_value() {
    assert_eq!(
        roundtrip(json!({"a": 1, "b": -1, "c": 1.5}), json!({"a": 1, "b": -1, "c": 1.5})),
        json!({})
    );
    let patch = roundtrip(json!({"a": 1, "b": -1, "c": 1.5}), json!({"a": 2, "b": -2, "c": 2.5}));
    assert_eq!(patch, json!({"a": 2, "b": -2, "c": 2.5}));
    assert_eq!(roundtrip(json!({"a": 1}), json!({"a": 1.0})), json!({"a": 1.0}));
    assert_eq!(roundtrip(json!({"a": u64::MAX}), json!({"a": -1})), json!({"a": -1}));
}

/// Multiple watching connections sharing a `SharedRow` hash each row once total (not once per
/// watcher), while still producing identical patches and preserving omitted `timeBreakdown`
/// across multiple intermediate updates before splicing on reappearance.
#[test]
fn shared_row_shape_hashes_once_across_many_watchers() {
    let watchers_n = 8;
    let mut watchers: Vec<SentRows> = (0..watchers_n).map(|_| SentRows::default()).collect();
    let r1 = json!({
        "status": "running",
        "seq": 1,
        "title": "t",
        "timeBreakdown": {"totalMs": 1, "spans": spans(0..64, 63)},
        "tools": [{"name": "a"}, {"name": "b"}]
    });
    let r2 = json!({"status": "running", "seq": 2, "title": "t", "tools": [{"name": "a"}, {"name": "b"}]});
    let r3 = json!({"status": "running", "seq": 3, "title": "t2", "tools": [{"name": "a"}, {"name": "b"}]});
    let r4 = json!({
        "status": "idle",
        "seq": 4,
        "title": "t2",
        "timeBreakdown": {"totalMs": 4, "spans": spans(1..65, 64)},
        "tools": [{"name": "a"}, {"name": "b"}]
    });

    let mut held: Vec<Value> = vec![r1.clone(); watchers_n];
    for (step, row_val) in [r1, r2, r3, r4].into_iter().enumerate() {
        let cell = crate::hub::SharedRow::default();
        let shared_row = cell.get_or_build_for(watchers_n, || Some(row_val.clone())).unwrap();
        let before = hashed();
        let first_shape = cell.shape_for(&shared_row);
        let first_hashes = hashed() - before;
        assert!(first_hashes > 0, "first watcher hashes the row once");
        for (idx, w) in watchers.iter_mut().enumerate() {
            let before_w = hashed();
            let shape = cell.shape_for(&shared_row);
            assert!(
                Arc::ptr_eq(&first_shape, &shape),
                "watcher {idx} must reuse shared Arc<Shape>"
            );
            assert_eq!(hashed() - before_w, 0, "watcher {idx} must not re-hash shared row");
            match w.change_with_shape("s", true, &shared_row, shape) {
                Change::Whole { row_seq } => {
                    assert_eq!(step, 0);
                    assert_eq!(row_seq, 1);
                }
                Change::Patch { patch, row_seq } => {
                    assert_eq!(row_seq as usize, step + 1);
                    if step == 1 || step == 2 {
                        assert!(
                            patch.get("timeBreakdown").is_none(),
                            "omitted chart stays held: {patch}"
                        );
                    }
                    if step == 3 {
                        assert_eq!(patch["timeBreakdown"]["spans"]["$splice"][0], 1, "{patch}");
                    }
                    apply(&mut held[idx], &patch);
                    if step == 3 {
                        assert_eq!(held[idx], row_val);
                    }
                }
            }
        }
        cell.release();
    }
}

/// Measures 8 watchers processing 200 updates to a 512-span row: per-watcher `change` (re-hashing
/// each watcher) vs shared `SharedRow::shape_for` + `change_with_shape` (hashing once).
#[test]
#[ignore = "manual session_patch fan-out measurement"]
fn session_patch_eight_watcher_fanout_cost() {
    use std::time::Instant;
    let watchers_n = 8;
    let updates = 200u64;
    let rows_data: Vec<Value> = (0..=updates)
        .map(|u| {
            json!({
                "sessionId": "s",
                "status": if u % 2 == 0 { "running" } else { "idle" },
                "seq": u + 1,
                "title": "Long running session",
                "preview": format!("Step {u} output preview text"),
                "timeBreakdown": {
                    "totalMs": (u + 1) * 100,
                    "spans": spans(u..u + 512, u + 511),
                },
                "tools": [{"name": "Bash"}, {"name": "Read"}, {"name": "Edit"}],
                "mcpServers": [{"name": "cmux", "status": "ready"}],
            })
        })
        .collect();

    // Unshared (each watcher hashes the row independently)
    let mut unshared_watchers: Vec<SentRows> =
        (0..watchers_n).map(|_| SentRows::default()).collect();
    for w in &mut unshared_watchers {
        let _ = w.change("s", true, &rows_data[0]);
    }
    let started = Instant::now();
    for row in &rows_data[1..] {
        for w in &mut unshared_watchers {
            let _ = std::hint::black_box(w.change("s", true, row));
        }
    }
    let unshared_ms = started.elapsed().as_secs_f64() * 1e3;

    // Shared (SharedRow::shape_for hashes once per row, shared across all 8 watchers)
    let mut shared_watchers: Vec<SentRows> = (0..watchers_n).map(|_| SentRows::default()).collect();
    let init_cell = crate::hub::SharedRow::default();
    let init_row = init_cell.get_or_build_for(watchers_n, || Some(rows_data[0].clone())).unwrap();
    for w in &mut shared_watchers {
        let _ = w.change_with_shape("s", true, &init_row, init_cell.shape_for(&init_row));
    }
    init_cell.release();
    let started = Instant::now();
    for row in &rows_data[1..] {
        let cell = crate::hub::SharedRow::default();
        let shared_row = cell.get_or_build_for(watchers_n, || Some(row.clone())).unwrap();
        for w in &mut shared_watchers {
            let shape = cell.shape_for(&shared_row);
            let _ = std::hint::black_box(w.change_with_shape("s", true, &shared_row, shape));
        }
        cell.release();
    }
    let shared_ms = started.elapsed().as_secs_f64() * 1e3;
    eprintln!(
        "SESSION-PATCH-FANOUT watchers={watchers_n} updates={updates} unshared_ms={unshared_ms:.1} shared_ms={shared_ms:.1} speedup={:.2}x",
        unshared_ms / shared_ms
    );
}

/// Concurrent watchers on separate threads calling `SharedRow::shape_for` coordinate on the
/// first build so the row is hashed only once total across all threads.
#[test]
fn concurrent_watchers_hash_shared_row_once() {
    use std::sync::{Barrier, atomic::AtomicUsize};

    let threads = 8usize;
    let row_val = json!({
        "status": "running",
        "seq": 42,
        "title": "concurrent",
        "timeBreakdown": {"totalMs": 42, "spans": spans(0..128, 127)},
        "tools": [{"name": "Bash"}, {"name": "Read"}],
    });
    let expected_hashes = {
        let before = hashed();
        let _ = shape_of(&row_val);
        hashed() - before
    };
    let cell = crate::hub::SharedRow::default();
    let shared_row = cell.get_or_build_for(threads, || Some(row_val)).unwrap();
    let barrier = Barrier::new(threads);
    let total_hashes = AtomicUsize::new(0);
    let shapes: Vec<Arc<Shape>> = std::thread::scope(|scope| {
        let handles: Vec<_> = (0..threads)
            .map(|_| {
                scope.spawn(|| {
                    barrier.wait();
                    let before = hashed();
                    let shape = cell.shape_for(&shared_row);
                    total_hashes.fetch_add(hashed() - before, Ordering::Relaxed);
                    shape
                })
            })
            .collect();
        handles.into_iter().map(|h| h.join().unwrap()).collect()
    });
    assert_eq!(
        total_hashes.load(Ordering::Relaxed),
        expected_hashes,
        "concurrent watchers must hash the shared row once total"
    );
    for shape in &shapes[1..] {
        assert!(Arc::ptr_eq(&shapes[0], shape), "every concurrent watcher shares the same Arc");
    }
    cell.release();
}

#[test]
fn shape_interns_object_key_tuples_shares_kept_chart_and_bounds_pools() {
    let row_a = json!({
        "id": "s1",
        "status": "running",
        "updatedAt": 100,
        "queue": [],
        "usageWarnings": [],
        "timeBreakdown": {"spans": spans(0..16, 16), "categories": {"read": 10}},
    });
    let row_b = json!({
        "id": "s2",
        "status": "idle",
        "updatedAt": 200,
        "queue": [],
        "usageWarnings": [],
        "timeBreakdown": {"spans": spans(0..16, 16), "categories": {"read": 20}},
    });

    let shape_a = shape_of(&row_a);
    let shape_b = shape_of(&row_b);
    assert!(
        shape_a.shares_keys(&shape_b),
        "rows with identical key schemas must share one interned key tuple"
    );
    assert!(
        shape_a.get("timeBreakdown").unwrap().shares_keys(shape_b.get("timeBreakdown").unwrap()),
        "nested sub-objects with identical keys must share one interned key tuple"
    );
    assert_eq!(
        std::mem::size_of::<Shape>(),
        16,
        "Shape enum must remain 16 bytes (4 per cache line)"
    );
    assert!(
        shape_a.get("queue").unwrap().shares_array(shape_b.get("queue").unwrap()),
        "empty JSON arrays must share the static EMPTY_ARRAY sentinel"
    );

    // Preserving `kept_chart` when a change omits `timeBreakdown` must be an O(1) Arc share,
    // never a deep clone of `timeBreakdown` or its `spans` array.
    let mut sent = SentRows::default();
    let shared_first = Arc::new(shape_a);
    assert!(matches!(
        sent.change_with_shape("s1", true, &row_a, Arc::clone(&shared_first)),
        Change::Whole { row_seq: 1 }
    ));
    let omitted = json!({"id": "s1", "status": "running", "updatedAt": 101, "queue": [], "usageWarnings": []});
    assert!(matches!(sent.change("s1", true, &omitted), Change::Patch { row_seq: 2, .. }));
    let kept = sent.rows.get("s1").unwrap().kept_chart.as_ref().expect("kept_chart preserved");
    assert!(
        kept.shares_object(shared_first.get("timeBreakdown").unwrap()),
        "kept_chart must share the Arc<ObjectShape> from the previous row without cloning spans"
    );

    // Flooding distinct dynamic schemas past pool caps must keep both weak pools bounded.
    let _flood: Vec<Shape> = (0..(keys::MAX_KEY_TUPLES + 128))
        .map(|i| {
            let mut m = Map::new();
            m.insert(format!("dyn_k_{i}"), json!(i));
            shape_of(&Value::Object(m))
        })
        .collect();
    let (tuples, strings) = keys::pool_counts();
    assert!(tuples <= keys::MAX_KEY_TUPLES, "KEY_TUPLES grew past cap: {tuples}");
    assert!(strings <= keys::MAX_KEY_STRINGS, "KEY_STRINGS grew past cap: {strings}");
}

#[test]
fn sent_rows_lru_order_stays_in_sync_across_patches_resends_full_flips_and_forgets() {
    let mut rows = SentRows::bounded(3);
    let check_invariants = |r: &SentRows| {
        assert_eq!(r.rows.len(), r.order.len(), "rows and order must stay 1:1");
        for (k, sent) in &r.rows {
            assert_eq!(r.order.get(&sent.used), Some(k), "order entry mismatch for {k}");
        }
    };

    rows.change("a", false, &json!({"n": 1}));
    rows.change("b", false, &json!({"n": 1}));
    rows.change("c", false, &json!({"n": 1}));
    check_invariants(&rows);

    // Patch refreshes `a` (making `b` oldest).
    assert!(matches!(rows.change("a", false, &json!({"n": 2})), Change::Patch { row_seq: 2, .. }));
    check_invariants(&rows);

    // Flipping `full` on `b` sends Whole and updates its LRU stamp (making `c` oldest).
    assert!(matches!(rows.change("b", true, &json!({"n": 2})), Change::Whole { row_seq: 2 }));
    check_invariants(&rows);

    // Requesting resend on `c` sends Whole and updates its LRU stamp (making `a` oldest).
    rows.resend("c");
    assert!(matches!(rows.change("c", false, &json!({"n": 2})), Change::Whole { row_seq: 2 }));
    check_invariants(&rows);

    // Inserting `d` evicts `a` (the least recently sent).
    assert!(matches!(rows.change("d", false, &json!({"n": 1})), Change::Whole { row_seq: 1 }));
    check_invariants(&rows);
    assert!(!rows.rows.contains_key("a"), "oldest row `a` must be evicted");
    assert!(
        rows.rows.contains_key("b") && rows.rows.contains_key("c") && rows.rows.contains_key("d")
    );

    // Forgetting `b` removes both its row and its order stamp.
    rows.forget("b");
    check_invariants(&rows);
    assert_eq!(rows.rows.len(), 2);
}

#[test]
fn schema_match_fast_path_produces_identical_patches_to_general_merge_join() {
    let old = json!({
        "a": 1,
        "b": {"x": 10, "y": "same", "z": [1, 2, 3]},
        "c": "unchanged",
        "d": null,
        "e": [],
        "f": "cleared",
        "g": null,
    });
    let new = json!({
        "a": 2,
        "b": {"x": 11, "y": "same", "z": [1, 2, 3, 4]},
        "c": "unchanged",
        "d": "now-set",
        "e": [],
        "f": null,
        "g": null,
    });
    let s_old = shape_of(&old);
    let s_new = shape_of(&new);
    assert!(s_old.shares_keys(&s_new), "fast path preconditions must hold");
    let patch = roundtrip(old.clone(), new.clone());
    assert_eq!(
        patch,
        json!({
            "a": 2,
            "b": {"x": 11, "z": {"$splice": [0, 3, [4]]}},
            "d": "now-set",
            "f": null,
        })
    );
    // Identical row returns empty patch (no changed fields).
    let mut rows = SentRows::default();
    let s = Arc::new(s_old);
    rows.change_with_shape("same", false, &old, Arc::clone(&s));
    let Change::Patch { patch, .. } = rows.change_with_shape("same", false, &old, s) else {
        panic!("expected patch");
    };
    assert_eq!(patch, json!({}));
}
