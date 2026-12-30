use super::*;
use cmux_json::JsonSet as _;

#[test]
fn a_row_round_trips_and_lists_with_no_member_twice() {
    let summary = json!({
        "sessionId": "s1", "name": "hb/x", "status": "running", "peer": "hb",
        "stale": false, "peerState": "old", "tags": {"mux.parent": "p", "mux.handle": "h"},
        "title": "t".repeat(400), "tools": [{"name": "a"}], "toolsMutable": true,
        "timeBreakdown": {"totalMs": 9, "spans": [{"turnId": "t1"}]},
        "updatedAt": 5, "createdAt": 3, "pendingPermissions": 2,
    });
    let row = PeerRow::new(&summary);
    assert_eq!(row.value(), summary);
    assert_eq!(row, PeerRow::new(&row.value()));
    assert_eq!(row.pair(), Some(("p".into(), "h".into())));
    assert_eq!((row.updated_ms(), row.created_at(), row.pending_permissions()), (5, Some(3), 2));
    let listed: Value = serde_json::from_str(&row.listed(Some("connected"), false)).unwrap();
    let mut want = super::super::views::without_summary_tools(summary.clone());
    want.set("peerState", json!("connected"));
    assert_eq!(listed, want);
    let with: Value = serde_json::from_str(&row.listed(None, true)).unwrap();
    assert_eq!(with, summary);
    assert_eq!(row.listed(None, true).matches("\"stale\"").count(), 1);
    assert_eq!(row.listed(Some("x"), true).matches("\"peerState\"").count(), 1);
    assert_eq!(serde_json::to_value(&row).unwrap(), summary);
    // A row with no chart keeps the one the row before it had; one with a chart keeps its own.
    let bare = PeerRow::new(&json!({"sessionId": "s1", "status": "running"}));
    let kept = bare.clone().keeping_time_breakdown(Some(&row));
    assert_eq!(kept.value()["timeBreakdown"], summary["timeBreakdown"]);
    assert_eq!(kept.value()["status"], "running");
    assert!(kept.changed_text(false).find("timeBreakdown").is_none());
    let own = PeerRow::new(&json!({"sessionId": "s1", "timeBreakdown": {"totalMs": 1}}));
    assert_eq!(own.clone().keeping_time_breakdown(Some(&row)), own);
    assert_eq!(bare.clone().keeping_time_breakdown(Some(&bare)), bare);
    assert_eq!(bare.clone().keeping_time_breakdown(None), bare);
}

#[test]
fn an_empty_or_non_object_row_lists_as_it_was() {
    let empty = PeerRow::new(&json!({}));
    assert_eq!(empty.listed(Some("ok"), false), r#"{"stale":false,"peerState":"ok"}"#);
    assert_eq!(PeerRow::new(&Value::Null).listed(None, false), "null");
    assert_eq!(PeerRow::new(&json!([1])).value(), json!([1]));
}

fn heavy_tools(count: usize) -> Value {
    let items: Vec<Value> = (0..count)
        .map(|i| {
            json!({
                "name": format!("tool_{i}"),
                "description": "Executes a structured workspace operation with validated inputs",
                "inputSchema": {"type": "object", "properties": {"path": {"type": "string"}, "limit": {"type": "integer"}}},
            })
        })
        .collect();
    Value::Array(items)
}

fn heavy_time_breakdown(spans: usize) -> Value {
    let list: Vec<Value> = (0..spans)
        .map(|i| {
            json!({
                "turnId": format!("turn-{i:04}"),
                "startedAt": 1_700_000_000_000u64 + (i as u64) * 1000,
                "endedAt": 1_700_000_000_500u64 + (i as u64) * 1000,
                "toolMs": 220,
                "modelMs": 280,
                "category": "code",
            })
        })
        .collect();
    json!({"totalMs": spans * 500, "spans": list})
}

#[test]
fn interns_tools_hot_fields_shares_hot_on_clone_and_bounds_weak_pools() {
    let tools = heavy_tools(40);
    let chart = heavy_time_breakdown(64);
    let row_a = PeerRow::new(&json!({
        "sessionId": "s1", "name": "box-a/one", "status": "running", "peer": "box-a",
        "harness": "claude-code", "family": "claude",
        "stale": false, "peerState": "connected", "tools": tools, "toolsMutable": true,
        "timeBreakdown": chart, "tags": {}, "updatedAt": 100,
    }));
    let row_b = PeerRow::new(&json!({
        "sessionId": "s2", "name": "box-a/two", "status": "running", "peer": "box-a",
        "harness": "claude-code", "family": "claude",
        "stale": false, "peerState": "connected", "tools": tools, "toolsMutable": true,
        "timeBreakdown": chart, "tags": {}, "updatedAt": 200,
    }));

    assert!(row_a.shares_tools(&row_b), "identical tools arrays must share one Arc<str>");
    assert!(row_a.shares_peer_name(&row_b), "identical peer names must share one Arc<str>");
    assert!(row_a.shares_status(&row_b), "identical status values must share one Arc<str>");
    assert!(
        row_a.clone().shares_hot(&row_a),
        "PeerRow::clone must share Arc<Hot> with zero copies"
    );
    assert!(
        std::mem::size_of::<PeerRow>() <= 96,
        "PeerRow inline size grew unexpectedly: {}",
        std::mem::size_of::<PeerRow>()
    );

    // Flooding distinct dynamic tools and peer names past pool limits keeps both pools bounded.
    let _flood: Vec<PeerRow> = (0..(intern::MAX_TOOLS_POOL + 32))
        .map(|i| {
            PeerRow::new(&json!({
                "sessionId": format!("flood-{i}"),
                "status": format!("custom-status-{i}"),
                "peer": format!("custom-peer-{i}"),
                "tools": [{"name": format!("unique_tool_{i}")}],
            }))
        })
        .collect();
    let (tools_pool, short_pool) = intern::pool_counts();
    assert!(tools_pool <= intern::MAX_TOOLS_POOL, "TOOLS_POOL exceeded cap: {tools_pool}");
    assert!(short_pool <= intern::MAX_SHORT_POOL, "SHORT_POOL exceeded cap: {short_pool}");
}

#[test]
fn listed_and_lean_changed_text_avoid_over_allocating_skipped_payloads() {
    let tools = heavy_tools(120);
    let chart = heavy_time_breakdown(256);
    let summary = json!({
        "sessionId": "s1", "name": "box/chat", "status": "idle", "peer": "box",
        "stale": false, "peerState": "connected",
        "title": "short title",
        "tools": tools, "toolsMutable": true,
        "timeBreakdown": chart,
        "updatedAt": 1000,
    });
    let row = PeerRow::new(&summary);
    let full = row.text();
    assert!(full.len() > 40_000, "fixture must be heavy: {} bytes", full.len());

    let listed = row.listed(Some("connected"), false);
    assert!(
        listed.capacity() < 4096,
        "listed(..., false) over-allocated {} bytes for {} byte list row",
        listed.capacity(),
        listed.len()
    );

    let census = row.changed_text(false);
    assert!(
        census.capacity() < 4096,
        "changed_text(false) over-allocated {} bytes for {} byte census row",
        census.capacity(),
        census.len()
    );

    let lean_with_tools = row.changed_text_with_options(true, false);
    let parsed: Value = serde_json::from_str(&lean_with_tools).unwrap();
    assert!(parsed.get("tools").is_some(), "tools must remain when tools=true");
    assert!(parsed.get("timeBreakdown").is_none(), "timeBreakdown must be omitted when lean");
    assert!(
        lean_with_tools.capacity() + 16_000 < full.len(),
        "lean changed_text must not reserve capacity for omitted timeBreakdown: cap={} full={}",
        lean_with_tools.capacity(),
        full.len()
    );

    // Special characters in peerState escape identically to serde_json.
    let weird = "re\"con\\nect\n1";
    let listed_weird: Value = serde_json::from_str(&row.listed(Some(weird), false)).unwrap();
    assert_eq!(listed_weird["peerState"], weird);
}

#[test]
fn fast_mark_stale_and_stale_announced_match_full_value_mark_stale_and_share_heavy_apart() {
    let tools = heavy_tools(32);
    let chart = heavy_time_breakdown(32);
    let cases = vec![
        json!({
            "sessionId": "s-running", "name": "hb/run", "status": "running", "state": "running",
            "peer": "hb", "stale": false, "peerState": "connected",
            "title": "deploy the release", "tags": {"spawnedBy": "coord", "mux.parent": "p", "mux.handle": "h"},
            "stuckReason": "slow", "stuckSince": 10, "stuckError": "timeout",
            "turn": {"startedAt": 50, "prompt": "go"},
            "tools": tools, "toolsMutable": true, "timeBreakdown": chart,
            "updatedAt": 100, "createdAt": 10, "pendingPermissions": 1,
        }),
        json!({
            "sessionId": "s-no-stale-key", "name": "hb/idle", "status": "idle", "peer": "hb",
            "title": "t".repeat(400),
            "lastTurn": {"status": "completed", "endedAt": 80},
            "tools": tools, "timeBreakdown": chart, "updatedAt": 90,
        }),
        json!({
            "sessionId": "s-closed", "name": "hb/done", "status": "closed", "peer": "hb",
            "tools": tools, "timeBreakdown": chart, "updatedAt": 70,
        }),
        json!({}),
        Value::Null,
    ];

    for original in cases {
        let before = PeerRow::new(&original);
        let mut fast = before.clone();
        let fast_changed = fast.mark_stale(Some(555));

        let mut ref_val = before.value();
        let ref_changed = super::super::peer_cache::mark_stale(&mut ref_val, Some(555));
        let reference = PeerRow::new(&ref_val);

        assert_eq!(fast_changed, ref_changed, "changed mismatch for {original}");
        assert_eq!(fast.value(), reference.value(), "value mismatch for {original}");
        assert_eq!(
            serde_json::from_str::<Value>(&fast.listed(Some("stale"), false)).unwrap(),
            serde_json::from_str::<Value>(&reference.listed(Some("stale"), false)).unwrap(),
        );
        assert_eq!(
            serde_json::from_str::<Value>(&fast.changed_text_with_options(true, false)).unwrap(),
            serde_json::from_str::<Value>(&reference.changed_text_with_options(true, false))
                .unwrap(),
        );
        assert_eq!(fast.status(), reference.status());
        assert_eq!(fast.stale(), reference.stale());
        assert_eq!(fast.last_seen(), reference.last_seen());
        if original.is_object() && fast_changed {
            assert_eq!(fast, reference, "packed PeerRow equality must hold after fast mark_stale");
            if original.get("tools").is_some() {
                assert!(fast.shares_tools(&before), "mark_stale must preserve shared tools Arc");
            }
            if original.get("timeBreakdown").is_some() {
                assert!(
                    fast.shares_time_breakdown(&before),
                    "mark_stale must preserve shared timeBreakdown Arc"
                );
            }
            let announced = PeerRow::stale_announced(&before, &fast, Some(555));
            assert!(announced.shares_hot(&fast));
            assert_eq!(announced.value(), reference.value());
            assert_eq!(
                serde_json::from_str::<Value>(&announced.listed(Some("stale"), false)).unwrap(),
                serde_json::from_str::<Value>(&reference.listed(Some("stale"), false)).unwrap(),
            );
            // Calling mark_stale a second time with the same last_seen is idempotent.
            assert!(!fast.mark_stale(Some(555)));
        }
    }
}

#[test]
#[ignore = "manual performance benchmark for PR #1k"]
fn pr1k_measure_peer_row_perf() {
    use std::time::Instant;
    let tools = heavy_tools(120);
    let chart = heavy_time_breakdown(256);
    let template = json!({
        "sessionId": "s-bench", "name": "box/chat", "status": "running", "state": "running",
        "peer": "box-1", "harness": "claude-code", "family": "claude",
        "stale": false, "peerState": "connected",
        "title": "Investigate performance hotspot in remote session mirroring",
        "tags": {"mux.parent": "p1", "mux.handle": "h1"},
        "turn": {"startedAt": 1_700_000_000_000u64, "prompt": "profile acpmux"},
        "tools": tools, "toolsMutable": true, "timeBreakdown": chart,
        "updatedAt": 1_700_000_010_000u64, "createdAt": 1_700_000_000_000u64,
    });
    let tools_bytes = serde_json::to_string(&tools).unwrap().len();
    let chart_bytes = serde_json::to_string(&chart).unwrap().len();
    let rows: Vec<PeerRow> = (0..200)
        .map(|i| {
            let mut v = template.clone();
            v["sessionId"] = json!(format!("s-{i:04}"));
            PeerRow::new(&v)
        })
        .collect();
    let all_share_tools = rows.windows(2).all(|w| w[0].shares_tools(&w[1]));
    assert!(all_share_tools);
    let full_bytes = rows[0].text().len();
    let listed_sample = rows[0].listed(Some("connected"), false);

    // 1. mark_stale fast path vs naive full value() + mark_stale + PeerRow::new
    let t0 = Instant::now();
    for r in &rows {
        let mut copy = r.clone();
        assert!(copy.mark_stale(Some(1_700_000_020_000)));
    }
    let fast_stale_us = t0.elapsed().as_micros();

    let t1 = Instant::now();
    for r in &rows {
        let mut v = r.value();
        let before = v.clone();
        assert!(super::super::peer_cache::mark_stale(&mut v, Some(1_700_000_020_000)));
        assert_ne!(v, before);
        let _ = PeerRow::new(&v);
    }
    let naive_stale_us = t1.elapsed().as_micros();

    // 2. lean changed_text_with_options(true, false) + parse vs changed_text(true) + parse + strip
    let t2 = Instant::now();
    for r in &rows {
        let v: Value = serde_json::from_str(&r.changed_text_with_options(true, false)).unwrap();
        std::hint::black_box(v);
    }
    let lean_parse_us = t2.elapsed().as_micros();

    let t3 = Instant::now();
    for r in &rows {
        let mut v: Value = serde_json::from_str(&r.changed_text(true)).unwrap();
        if let Some(obj) = v.as_object_mut() {
            obj.remove(super::super::views::CENSUS_LEAVES_OUT);
        }
        std::hint::black_box(v);
    }
    let full_parse_us = t3.elapsed().as_micros();

    eprintln!(
        "PR1K_PEER_ROW: size_of={}B tools={}B chart={}B full={}B listed_len={}B listed_cap={}B | tools_dedup_1000_rows_saved={}KiB | mark_stale_200: fast={}us vs naive={}us ({:.2}x) | lean_parse_200: fast={}us vs naive={}us ({:.2}x)",
        std::mem::size_of::<PeerRow>(),
        tools_bytes,
        chart_bytes,
        full_bytes,
        listed_sample.len(),
        listed_sample.capacity(),
        (tools_bytes * 999) / 1024,
        fast_stale_us,
        naive_stale_us,
        naive_stale_us as f64 / fast_stale_us.max(1) as f64,
        lean_parse_us,
        full_parse_us,
        full_parse_us as f64 / lean_parse_us.max(1) as f64,
    );
}
